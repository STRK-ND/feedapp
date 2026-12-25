# Two-factor authentication (TOTP) — setup prerequisite

The app supports optional two-factor sign-in with a TOTP authenticator app via
Firebase Authentication multi-factor. Enrollment and sign-in challenges are
powered by Firebase Identity Platform, so the Firebase project must have it
enabled before enrollment can succeed on a device:

1. Open the Firebase console for the project and upgrade **Authentication** to
   **Identity Platform** (this enables the multi-factor APIs and may require
   the Blaze billing plan).
2. In **Authentication → Sign-in method → Advanced**, enable the **TOTP**
   second factor and save.
3. Rebuild/reinstall the app (no code changes needed).

Behavior in the app:

- **Settings → Account → Two-factor authentication** enrolls an authenticator:
  the dialog shows the setup key to add to the authenticator app, then asks
  for the first 6-digit code before the factor is activated.
- When two-factor is enabled, signing in with email/password or Google asks
  for the authenticator code before completing sign-in; cancelling leaves the
  user signed out.
- Disabling from Settings removes the enrolled factor.

If the project does not have multi-factor enabled, the settings enrollment
attempt shows a clear "not available for this account right now" message
rather than crashing.
