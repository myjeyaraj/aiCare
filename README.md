# ai_care

Project for care service with AI.

## Running the app against Supabase

1. Copy `env.example.json` to `env.json` (it is git-ignored) and fill in:
   - `SUPABASE_URL`: Supabase dashboard > Project Settings > API > Project URL
   - `SUPABASE_PUBLISHABLE_KEY`: the **publishable** (or legacy anon) key.
     Never put the `service_role` / secret key in the app.
2. Run:

   ```sh
   flutter pub get
   flutter run --dart-define-from-file=env.json
   ```

Without `env.json` the app starts on a "Supabase is not configured" screen.

The voice-note demo records on Android, iOS and macOS. It needs a test user
in Supabase Auth, the `visit-audio` storage bucket and the
`process-visit-audio` edge function deployed with `OPENAI_API_KEY` set
(`supabase secrets set OPENAI_API_KEY=...`).
