// One-shot health check + daily numbers as Markdown, for the scheduled Claude tasks and for a quick look.
// node analytics/check.js            → prints the report
// node analytics/check.js --notify   → also sends Mac notifications for critical problems
// node analytics/check.js --save     → also writes analytics/reports/YYYY-MM-DD.md
const fs = require('node:fs');
const path = require('node:path');
const { metrics, checkAndNotify } = require('./server.js');

(async () => {
  const m = process.argv.includes('--notify') ? await checkAndNotify() : await metrics();
  const t = m.db.days?.at(-1) || {};
  const s = m.stripe, o = m.openai;
  const date = new Date().toLocaleDateString('en-CA');
  const lines = [
    `# popup report ${date}`,
    '',
    m.alerts.length ? '## Problems' : '## Problems: none',
    ...m.alerts.map((a) => `- **${a.level === 'critical' ? 'CRITICAL' : 'warning'}** ${a.text}`),
    '',
    '## Today',
    `- Active users: ${t.active_users ?? '?'} · New users: ${t.new_users ?? '?'} · Listings: ${t.listings ?? '?'}`,
    `- Payments: ${s.succeeded ?? '?'} (${s.succeededCents != null ? `$${(s.succeededCents / 100).toFixed(2)}` : '?'}) · Failed: ${s.failed ?? '?'}`,
    `- Support emails: ${m.mail.received ?? '?'}`,
    `- OpenAI credit: ${o.remaining != null ? `$${o.remaining.toFixed(2)}, $${o.perDay.toFixed(3)}/day this week` : o.error || 'balance not set'}`,
    '',
    '## Checks',
    ...m.checks.map((c) => `- ${c.ok ? 'OK' : c.level === 'critical' ? 'FAIL' : 'WARN'} ${c.name}: ${c.detail}`),
  ];
  const report = lines.join('\n') + '\n';
  if (process.argv.includes('--save')) {
    const dir = path.join(__dirname, 'reports');
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, `${date}.md`), report);
  }
  process.stdout.write(report);
})().catch((e) => {
  console.error(e);
  process.exit(1);
});
