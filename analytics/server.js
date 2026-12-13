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

async function metrics() {
  const [db, stripe, mail, openai] = await Promise.all([
    settle(supabaseDaily()), settle(stripeToday()), settle(supportMailToday()), settle(openaiCredits()),
  ]);
  const alerts = [];
  if (openai.low) alerts.push(`OpenAI credits: ${runway(openai)} Top up before the AI camera stops working.`);
  if (stripe.failed) alerts.push(`${stripe.failed} payment${stripe.failed > 1 ? 's' : ''} failed today.`);
  return { at: new Date().toISOString(), tz: TZ, db, stripe, mail, openai, alerts };
}

// Mac notification once a day while the server runs.
let lastNotified = '';
async function checkAndNotify() {
  const o = await settle(openaiCredits());
  const day = new Date().toDateString();
  if (o.low && lastNotified !== day) {
    lastNotified = day;
    const msg = `OpenAI credits: ${runway(o)}`;
    execFile('osascript', ['-e', `display notification ${JSON.stringify(msg)} with title "popup" sound name "Ping"`]);
  }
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
  checkAndNotify();
  setInterval(checkAndNotify, 30 * 60 * 1000);
}

module.exports = { metrics };
