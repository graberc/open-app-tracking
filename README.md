# Open App Tracking

Privacy-first usage tracking for your own app, stored in **your own Supabase project** and nowhere else.
No third-party analytics company ever sees the data.

It has three parts:

| Part | What it is |
| --- | --- |
| [`Sources/AppTracking`](Sources/AppTracking) | A small Swift package (iOS 16+, macOS 13+) that your app uses to send events. |
| [`supabase/schema.sql`](supabase/schema.sql) | The tables and database functions. Run it once in your project. |
| [`dashboard/index.html`](dashboard/index.html) | A one-file dashboard: people per day, what they do, screens, load times, versions, and a lookup for one person's bug report. |

Made for [Game Night Sync](https://gamenightsync.com). MIT licensed; use it in your own apps.

## Privacy, by design

- **Random IDs, not people.** Each install gets a random ID. Events carry an event name, a screen, an optional number
  (like a load time in milliseconds) and a few short details. Never names, emails, locations or device identifiers.
- **One locked link, for bug reports.** If someone is signed in, the server notes which account that random ID belongs to,
  in a table nobody can read through the API. Only the dashboard's admins can use it, through one function, to look
  into a specific person's bug.
- **Off switch.** `Tracker.shared.isEnabled = false` empties the queue and stops sending. Put a switch in your settings.
- **Battery friendly.** No timers. Events go out in batches of 20, when the app goes to the background, and at launch.
- **Nothing to share.** The data stays in your database. There is no server of ours in the middle.

## Set up

1. **Database.** In the Supabase dashboard, open the SQL editor, paste [`supabase/schema.sql`](supabase/schema.sql) and run it.
   Then make yourself an admin:

   ```sql
   insert into tracking.admins (user_id) values ('<your auth user id>');
   ```

2. **App.** Add this repository as a Swift package (Xcode: File, Add Package Dependencies), then early in your app:

   ```swift
   import AppTracking

   Tracker.shared.configure(.init(
       supabaseURL: URL(string: "https://YOUR-PROJECT.supabase.co")!,
       apiKey: "sb_publishable_YOUR_KEY",                // public by design; never a service role key
       accessToken: { await myAuth.currentAccessToken() } // optional: links installs to accounts for bug lookups
   ))

   Tracker.shared.track("tab_open", screen: "home")
   Tracker.shared.trackDuration("screen_ready", screen: "home", since: openedAt)
   ```

   Event names are `lower_snake_case`, up to 48 characters. Two names get special treatment on the dashboard:
   `app_ready` and `screen_ready` with a `value` in milliseconds show up under load times, and `tab_open` with a
   `screen` shows up under screens opened.

3. **Dashboard.** Copy `dashboard/config.example.js` to `dashboard/config.js`, fill in your URL and publishable key,
   and open `dashboard/index.html` in a browser. Sign in with an admin's email (you get a one-time code). Your
   project's email template must include the code (`{{ .Token }}`).

## Limits and housekeeping

- `tracking_send` accepts at most 100 events a call and 5,000 events per install a day, and checks every name and size.
  Anyone with your publishable key could send junk events within those limits, as with any client-side analytics.
- Old events: `select tracking_prune(400);` (as an admin) deletes events older than 400 days.
- Want to remove everything: `drop schema tracking cascade;` and drop the `tracking_*` functions.

## Your privacy policy

Say plainly what you collect. A starting point is in [PRIVACY-TEMPLATE.md](PRIVACY-TEMPLATE.md).
On the App Store, declare "Product Interaction" and "Performance Data" as collected, not linked to identity
except for bug lookups, and not used for tracking.
