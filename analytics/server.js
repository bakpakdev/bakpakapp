// Local-only popup analytics. Run: node analytics/server.js  →  http://127.0.0.1:5055
// Never deploy this: it reads live secret keys from backend/.env and analytics/.env.
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const { execFile } = require('node:child_process');

for (const f of ['../backend/.env', '.env']) {
  const p = path.join(__dirname, f);
  if (fs.existsSync(p)) process.loadEnvFile(p);
}
const env = (k, d = '') => (process.env[k] || d).trim();
const PORT = Number(env('ANALYTICS_PORT', '5055'));
const TZ = Intl.DateTimeFormat().resolvedOptions().timeZone;
const DAYS = 14;

function startOfTodayUnix() {
  const d = new Date();
  d.setHours(0, 0, 0, 0);
  return Math.floor(d / 1000);
}

async function supabaseDaily() {
  const url = env('SUPABASE_URL');
  const key = env('SUPABASE_SERVICE_ROLE_KEY');
  if (!url || !key) return { error: 'SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY missing in backend/.env' };
  const res = await fetch(`${url}/rest/v1/rpc/analytics_daily`, {
    method: 'POST',
    headers: { apikey: key, Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ p_days: DAYS, p_tz: TZ }),
  });
  if (res.status === 404) return { error: 'Run supabase/migrate_analytics.sql in the Supabase SQL editor first.' };
  if (!res.ok) return { error: `Supabase ${res.status}: ${(await res.text()).slice(0, 200)}` };
  return { days: await res.json() };
}

// Stripe is the only place failed payments are recorded (the app's tables only keep paid/cancelled/expired).
async function stripeToday() {
  const key = env('ANALYTICS_STRIPE_KEY') || env('STRIPE_SECRET_KEY');
  if (!key) return { error: 'No Stripe key' };
  let succeeded = 0, failed = 0, succeededCents = 0, after = null;
  const reasons = {};
  for (let page = 0; page < 20; page++) {
    const q = new URLSearchParams({ 'created[gte]': String(startOfTodayUnix()), limit: '100' });
    if (after) q.set('starting_after', after);
    const res = await fetch(`https://api.stripe.com/v1/charges?${q}`, { headers: { Authorization: `Bearer ${key}` } });
    if (!res.ok) return { error: `Stripe ${res.status}: ${(await res.text()).slice(0, 200)}` };
    const body = await res.json();
    for (const c of body.data) {
      if (c.status === 'succeeded') { succeeded++; succeededCents += c.amount; }
      else if (c.status === 'failed') {
        failed++;
        const r = c.outcome?.seller_message || c.failure_message || c.failure_code || 'failed';
        reasons[r] = (reasons[r] || 0) + 1;
      }
    }
    if (!body.has_more) break;
    after = body.data.at(-1).id;
  }
  return { succeeded, failed, succeededCents, reasons, live: key.includes('_live_') };
}

// Written hourly by the "popup support mail count" Claude scheduled task, which reads Gmail through Claude's connector.
const MAIL_FILE = path.join(__dirname, 'support-mail.json');
function supportMailFromClaude(user) {
  if (!fs.existsSync(MAIL_FILE)) return { error: 'Waiting for the hourly Claude task to write analytics/support-mail.json', user };
  const f = JSON.parse(fs.readFileSync(MAIL_FILE, 'utf8'));
  const d = new Date();
  const today = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
  if (f.date !== today) return { received: 0, user, note: 'no count from Claude yet today' };
  const at = new Date(f.updatedAt).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  return { received: f.received, user, note: `counted by Claude at ${at}` };
}

// Gmail over IMAP with curl (ships with macOS). Needs a Google app password, not the account password.
function supportMailToday() {
  const user = env('SUPPORT_EMAIL', 'popupapp.support@gmail.com');
  const pass = env('SUPPORT_EMAIL_APP_PASSWORD').replace(/\s/g, '');
  if (!pass) return Promise.resolve(supportMailFromClaude(user));
  const d = new Date();
  const since = `${d.getDate()}-${'Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec'.split(' ')[d.getMonth()]}-${d.getFullYear()}`;
  return new Promise((resolve) => {
    // Credentials go in on stdin so they never show up in `ps`.
    const child = execFile('curl', ['-sS', '--max-time', '20', '-K', '-'], (err, stdout, stderr) => {
      if (err) return resolve({ error: `IMAP: ${(stderr || err.message).trim().slice(0, 200)}`, user });
      const line = stdout.split('\n').find((l) => l.startsWith('* SEARCH')) || '* SEARCH';
      const ids = line.replace('* SEARCH', '').trim().split(/\s+/).filter(Boolean);
      resolve({ received: ids.length, user });
    });
    child.stdin.end(
      `url = "imaps://imap.gmail.com:993/INBOX"\nuser = "${user}:${pass}"\nrequest = "SEARCH SINCE ${since}"\n`
    );
  });
}

// OpenAI has no balance API. Remaining = the balance you saw on the billing page − spend since then (Costs API).
// The alert is about runway, not a dollar floor: it fires when the last 7 days' pace would use up the credit soon.
async function openaiCredits() {
  const admin = env('OPENAI_ADMIN_KEY');
  const balance = Number(env('OPENAI_BALANCE_USD', 'NaN'));
  const asOf = env('OPENAI_BALANCE_AS_OF');
  const alertDays = Number(env('OPENAI_ALERT_DAYS', '14'));
  if (!admin) return { error: 'Add OPENAI_ADMIN_KEY to analytics/.env' };
  const now = Math.floor(Date.now() / 1000);
  const weekStart = now - 7 * 86400;
  const asOfStart = asOf ? Math.floor(new Date(`${asOf}T00:00:00`) / 1000) : now - 30 * 86400;
  const start = Math.min(asOfStart, weekStart);
  let spent = 0, today = 0, week = 0, page = null;
  const todayStart = startOfTodayUnix();
  for (let i = 0; i < 20; i++) {
    const q = new URLSearchParams({ start_time: String(start), bucket_width: '1d', limit: '180' });
    if (page) q.set('page', page);
    const res = await fetch(`https://api.openai.com/v1/organization/costs?${q}`, {
      headers: { Authorization: `Bearer ${admin}` },
    });
    if (!res.ok) return { error: `OpenAI ${res.status}: ${(await res.text()).slice(0, 200)}` };
    const body = await res.json();
    for (const b of body.data) {
      const v = b.results.reduce((s, r) => s + Number(r.amount?.value || 0), 0);
      if (b.start_time >= asOfStart) spent += v;
      if (b.end_time > weekStart) week += v;
      if (b.end_time > todayStart) today += v;
    }
    if (!body.has_more) break;
    page = body.next_page;
  }
  const remaining = Number.isFinite(balance) && asOf ? balance - spent : null;
  const perDay = week / 7;
  const daysLeft = remaining === null ? null : perDay > 0 ? remaining / perDay : Infinity;
  return {
    spent, today, perDay, remaining, daysLeft, alertDays, asOf: asOf || null,
    recommendTopUp: recommendTopUp(perDay),
    low: remaining !== null && (remaining <= 0 || daysLeft < alertDays),
  };
}

// Enough for ~2 months at the current pace, rounded up to $5, never under $10.
const recommendTopUp = (perDay) => Math.max(10, Math.ceil((perDay * 60) / 5) * 5);
console.assert(recommendTopUp(0) === 10 && recommendTopUp(0.5) === 30 && recommendTopUp(0.51) === 35, 'recommendTopUp');

const runway = (o) => `about $${o.remaining.toFixed(2)} left, ${Math.max(0, Math.floor(o.daysLeft))} days at this week's pace ($${o.perDay.toFixed(2)}/day). Add about $${o.recommendTopUp}.`;

const settle = (p) => p.catch((e) => ({ error: String(e.message || e) }));

const API = env('ANALYTICS_API_URL', 'https://popup-api-hwbg.onrender.com');
const SITE = env('ANALYTICS_SITE_URL', 'https://www.usepopupapp.com');

const timedFetch = (url, opts = {}, ms = 60_000) => fetch(url, { ...opts, signal: AbortSignal.timeout(ms) });

// Live health checks. Each returns { name, ok, level: 'critical' | 'warn', detail }.
async function healthChecks({ db, stripe, mail, openai }) {
  const supaUrl = env('SUPABASE_URL'), supaKey = env('SUPABASE_SERVICE_ROLE_KEY');
  const stripeKey = env('ANALYTICS_STRIPE_KEY') || env('STRIPE_SECRET_KEY');
  const dayAgo = Math.floor(Date.now() / 1000) - 86400;
  const stripeGet = (p) => timedFetch(`https://api.stripe.com/v1/${p}`, { headers: { Authorization: `Bearer ${stripeKey}` } }, 20_000)
    .then(async (r) => (r.ok ? r.json() : Promise.reject(new Error(`Stripe ${r.status}`))));
  const check = async (name, level, fn) => {
    try { return { name, level, ...(await fn()) }; }
    catch (e) { return { name, level, ok: false, detail: String(e.message || e).slice(0, 200) }; }
  };

  return Promise.all([
    // Render's free tier sleeps, so a slow first answer is normal; only no answer is a problem.
    check('Backend API', 'critical', async () => {
      const r = await timedFetch(`${API}/api/payments/health`);
      if (!r.ok) return { ok: false, detail: `${API} answered ${r.status}` };
      const h = await r.json();
      const bad = [!h.stripeConfigured && 'Stripe not configured', h.missingStripeEnv?.length && `missing ${h.missingStripeEnv.join(', ')}`,
        !h.supabaseServiceRole && 'Supabase key missing'].filter(Boolean);
      return { ok: !bad.length, detail: bad.join('; ') || `up · Stripe ${h.stripeEnvironment || 'configured'}` };
    }),
    check('Website', 'warn', async () => {
      const r = await timedFetch(SITE, {}, 20_000);
      return { ok: r.ok, detail: `${SITE} answered ${r.status}` };
    }),
    check('Supabase', 'critical', async () => ({ ok: !db.error, detail: db.error || 'database answering' })),
    check('Stripe API', 'critical', async () => ({ ok: !stripe.error, detail: stripe.error || (stripe.live ? 'live mode' : 'TEST mode key') })),
    check('Stripe webhooks', 'critical', async () => {
      const w = await stripeGet('webhook_endpoints?limit=20');
      const off = w.data.filter((e) => e.status !== 'enabled');
      return {
        ok: w.data.length > 0 && !off.length,
        detail: !w.data.length ? 'no webhook endpoints' : off.length ? `disabled: ${off.map((e) => e.url).join(', ')}` : `${w.data.length} enabled`,
      };
    }),
    check('Disputes (24h)', 'critical', async () => {
      const d = await stripeGet(`disputes?created[gte]=${dayAgo}&limit=100`);
      return { ok: !d.data.length, detail: d.data.length ? `${d.data.length} new dispute(s), respond in the Stripe dashboard` : 'none' };
    }),
    check('Failed payments today', 'warn', async () => ({
      ok: !stripe.failed,
      detail: stripe.failed ? Object.entries(stripe.reasons).map(([r, n]) => `${r} ×${n}`).join('; ') : 'none',
    })),
    check('Seller payouts (24h)', 'critical', async () => {
      const since = new Date(Date.now() - 86400_000).toISOString();
      const r = await timedFetch(`${supaUrl}/rest/v1/seller_payouts?select=failure_reason&status=eq.failed&created_at=gte.${since}`,
        { headers: { apikey: supaKey, Authorization: `Bearer ${supaKey}` } }, 20_000);
      if (!r.ok) return { ok: false, detail: `Supabase ${r.status}` };
      const rows = await r.json();
      return { ok: !rows.length, detail: rows.length ? `${rows.length} failed: ${[...new Set(rows.map((x) => x.failure_reason || '?'))].join('; ')}` : 'none failed' };
    }),
    check('OpenAI credit', 'critical', async () => ({
      ok: !openai.error && !openai.low,
      detail: openai.error || (openai.low ? runway(openai) : openai.remaining === null ? 'balance not set' : `$${openai.remaining.toFixed(2)} left`),
    })),
    check('Support mail count', 'warn', async () => {
      if (mail.error) return { ok: false, detail: mail.error };
      const f = fs.existsSync(MAIL_FILE) ? JSON.parse(fs.readFileSync(MAIL_FILE, 'utf8')) : null;
      const stale = f && Date.now() - new Date(f.updatedAt) > 3 * 3600_000;
      return { ok: !stale, detail: stale ? 'the hourly Claude task has not run in 3+ hours (is the Claude app open?)' : 'up to date' };
    }),
  ]);
}

async function metrics() {
  const [db, stripe, mail, openai] = await Promise.all([
    settle(supabaseDaily()), settle(stripeToday()), settle(supportMailToday()), settle(openaiCredits()),
  ]);
  const checks = await healthChecks({ db, stripe, mail, openai });
  const alerts = checks.filter((c) => !c.ok)
    .sort((a, b) => (a.level === b.level ? 0 : a.level === 'critical' ? -1 : 1))
    .map((c) => ({ level: c.level, text: `${c.name}: ${c.detail}` }));
  return { at: new Date().toISOString(), tz: TZ, db, stripe, mail, openai, checks, alerts };
}

const notify = (msg) => execFile('osascript', ['-e', `display notification ${JSON.stringify(msg)} with title "popup" sound name "Ping"`]);

// Mac notification for each critical problem, at most once a day per check.
const STATE_FILE = path.join(__dirname, '.notified.json');
async function checkAndNotify(m) {
  m = m || (await metrics());
  const day = new Date().toDateString();
  const seen = fs.existsSync(STATE_FILE) ? JSON.parse(fs.readFileSync(STATE_FILE, 'utf8')) : {};
  for (const a of m.alerts.filter((x) => x.level === 'critical')) {
    const key = a.text.split(':')[0];
    if (seen[key] === day) continue;
    seen[key] = day;
    notify(a.text);
  }
  fs.writeFileSync(STATE_FILE, JSON.stringify(seen));
  return m;
}

if (require.main === module) {
  http.createServer(async (req, res) => {
    try {
      if (req.url === '/api/metrics') {
        res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
        return res.end(JSON.stringify(await metrics()));
      }
      if (req.url === '/' || req.url === '/index.html') {
        res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
        return res.end(fs.readFileSync(path.join(__dirname, 'index.html')));
      }
      res.writeHead(404).end();
    } catch (e) {
      res.writeHead(500).end(String(e.message || e));
    }
  }).listen(PORT, '127.0.0.1', () => console.log(`popup analytics → http://127.0.0.1:${PORT}`));
  checkAndNotify().catch(console.error);
  setInterval(() => checkAndNotify().catch(console.error), 30 * 60 * 1000);
}

module.exports = { metrics, checkAndNotify };
