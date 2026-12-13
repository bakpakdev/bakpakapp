# popup analytics (local only)

A small dashboard that runs on this Mac. Don't deploy it: it reads live keys.

```bash
node analytics/server.js
```

Then open http://127.0.0.1:5055. It only listens on 127.0.0.1 and has no dependencies (Node 22+).

| Number | Comes from |
| --- | --- |
| Active users, new users, listings, paid meetups | Supabase function `analytics_daily` (`supabase/migrate_analytics.sql`, run once) |
| Payments and failed payments today | Stripe charges |
| Support emails today | Hourly Claude scheduled task (Gmail connector) writes `analytics/support-mail.json`, or IMAP with an app password |
| OpenAI credit left + low-credit alert | OpenAI Costs API (admin key) minus the balance you enter |

Keys: Supabase and Stripe come from `backend/.env`; the rest go in `analytics/.env` (see `.env.example`). Both are gitignored.
While the server runs it checks OpenAI credit every 30 minutes. When the last 7 days' pace would use it up within OPENAI_ALERT_DAYS (14), it shows a Mac notification once a day with a recommended top-up (about 2 months of use, at least $10).
After each top-up, update OPENAI_BALANCE_USD and OPENAI_BALANCE_AS_OF.

## Problem alerts

`node analytics/check.js` runs the live checks (backend on Render, website, Supabase, Stripe API/webhooks/disputes, failed payouts, OpenAI credit, support-mail counter) and prints a Markdown report. `--notify` sends a Mac notification for each critical problem (once a day per check), `--save` writes `analytics/reports/<date>.md`.
The dashboard shows the same checks as status pills. A daily 8 AM Claude scheduled task ("popup morning report") runs it and adds its read of any problems to the day's report.
