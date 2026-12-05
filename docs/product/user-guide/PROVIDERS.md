# Connect providers

Open **Providers** on the phone. Connect your existing plan account or set up reporting for
an organization, team or project you can access. You do not choose or change a subscription
tier in WardPulse. Each connection is independent.

| Family | Plan connection | Reporting connection |
| --- | --- | --- |
| OpenAI | <span id="codex-subscription">[Codex plan](/guide/providers-openai#codex-plan)</span> | <span id="openai-platform-reporting">[Platform reporting](/guide/providers-openai#platform-reporting)</span> |
| Anthropic | <span id="claude-subscription">[Claude plan](/guide/providers-anthropic#claude-plan)</span> (temporarily unavailable) | <span id="anthropic-organization-reporting">[Organization reporting](/guide/providers-anthropic#organization-reporting)</span> |
| Cursor | <span id="cursor-plan">[Cursor plan](/guide/providers-cursor#cursor-plan)</span> | <span id="cursor-team-admin-api">[Team Admin API](/guide/providers-cursor#team-admin-api)</span> |

Anthropic **Organization reporting** is available with a qualifying Claude Console key.
Reporting keys need their own organization or team access.

Plan and reporting connections have separate statuses. Connected rows do not confirm a
fresh Dashboard report.

Plan connections are experimental. Organization and team reporting need the corresponding
provider access. A personal plan login does not supply that access automatically.

## Gemini Apps Plan in Android Debug

Use Firefox for Android 153 or later with the development extension loaded.
[Load an extension temporarily on Android](https://extensionworkshop.com/documentation/develop/developing-extensions-for-firefox-for-android/)

1. In **Settings**, turn off **Demo mode** or **Mock data** if enabled to return to Live mode.
2. In **Providers → Google**, choose **Connect** on **Gemini Apps Plan**. Note the temporary action
   code, then choose **Open Firefox**.
3. In Firefox, open [Usage Limits in English](https://gemini.google.com/usage?hl=en) and
   sign in with the account you want to track. Run the extension action and check the
   account and windows. Enter WardPulse's action code and copy the reading from the preview.
4. Return to WardPulse, choose **Paste**, check the preview and choose **Approve**.

Open **Dashboard** to see the five-hour and weekly allowances. WardPulse shows a reset
when the page provides a verifiable time. If the code or capture expires, start a new import.

Use **Refresh** to import another reading for the saved account. Use **Reconnect** to set
up a different account and **Disconnect** to clear the local connection and report.

## Gemini API in Android Debug

For Android Debug, configure Google consent for `openid`,
`https://www.googleapis.com/auth/userinfo.email` and
`https://www.googleapis.com/auth/monitoring.read`. If the app has an external audience
and is in Testing, add your Google account as a test user. Create an Android OAuth
client for `app.wardpulse` using the signing certificate SHA-1 of your Debug APK.
[Create an Android OAuth client](https://developers.google.com/workspace/guides/create-credentials#android)
· [Find your signing SHA-1](https://developers.google.com/android/guides/client-auth)

Enable the [Cloud Monitoring API](https://docs.cloud.google.com/monitoring/api/enable-api).
Use a Google account with the `monitoring.timeSeries.list` permission on the project
you want to track. [Monitoring permissions](https://docs.cloud.google.com/monitoring/access-control)

1. In **Settings**, turn off **Demo mode** or **Mock data** if enabled to return to Live mode.
2. In **Providers → Google**, open **Gemini API** and choose **Connect**.
3. Enter the Cloud **Project ID** and choose your Google account. Check the account and
   project together, then confirm. Approve Google access to identify your account and
   read Monitoring metrics.
4. Open **Dashboard** after reporting succeeds to see request counts for the last
   30 completed UTC days.

Use **Refresh** on a verified connection. On Android 7, allow account access when prompted
so WardPulse can find the saved account. Choose **Reconnect** to change the account or
project, or if the saved account is missing from this phone. Choose **Disconnect** to
clear the local connection and report.

## Cursor browser fallback

If Cursor's built-in sign-in fails, follow [Advanced paste](/guide/providers-cursor#advanced-paste).
Desktop cookie instructions are available for <span id="chrome">[Chrome](/guide/providers-cursor#chrome)</span>,
<span id="firefox">[Firefox](/guide/providers-cursor#firefox)</span> and <span id="safari">[Safari](/guide/providers-cursor#safari)</span>, followed
by <span id="save-the-token">[saving the token in WardPulse](/guide/providers-cursor#save-the-token)</span>.

## Check the connection

OpenAI reporting uses an organization **Admin** key, Anthropic reporting uses an
**ordinary organization-scoped** key, and Cursor reporting uses a **Team** key. Each
needs the account's corresponding reporting rights. A personal plan login does not supply
them. Anthropic Console Admin values are rejected locally, including on replacement,
without changing the previous saved state.
For an accepted reporting value, saving the key starts a check. Read the result beside
the same connection:

| Status | What to do |
| --- | --- |
| **Checking…** | Wait for the report request to finish. |
| **Connected** | Reporting succeeded. Open Dashboard to read the available data. |
| **Not verified** | Reporting access for the saved key has not been confirmed. Refresh when available. |
| **Key rejected** | Check or replace the key in this reporting row. Anthropic Console Admin keys need an ordinary organization-scoped replacement. |
| **Access denied** | Check the key's reporting permissions and the account's access at the provider. |
| **Could not check** | Check the phone's connection and retry when available. |

A saved key alone does not mean Connected. A working plan login also does not confirm the
reporting key beside it. Connected describes current live access, not complete published
data. A source can have unknown totals or partial history while cost buckets are still
unpublished; retained Stale data keeps its original successful time. See
[Troubleshooting](/guide/troubleshooting) for other messages.

## Reconnect, change or remove a connection

- For **Codex plan**, tap the connected row and choose **Reconnect** or **Disconnect**.
  For **Cursor plan**, choose **Sign in again** to replace the dashboard login.
- Cancelling a replacement sign-in keeps the existing connection.
- To replace a reporting key, tap its row, enter the new **Value** and tap **Save**. Check the
  result beside that row. The saved key is not displayed back into the field.
- To change only **Label**, edit **Label**, leave **Value** blank and tap **Save**.
  Label names this connection on your phone.
- **Remove** clears the selected pasted credential. **Cancel** leaves it unchanged.

Confirmed removal prevents the local credential and obsolete data from being reused.
It does not revoke a reporting key at the provider. Revoke it in that
provider's key settings if needed; other WardPulse connections remain independent.

A plan with confirmed local removal switches to **Not connected** in the open row and leaves
usage views even if a later cleanup step fails. A separate message explains remaining local
cleanup or in-app Cursor session cleanup. If the row says **Unavailable · Retry check**, tap
that control to check its current state, or tap the row to reconnect. That unavailable state
does not confirm removal.
Checking again does not repeat a confirmed removal. Codex can still be removed locally when
its encrypted sign-in material cannot be read, provided local removal can be confirmed.
Provider sign-out is best effort when that material is available; local removal does not
guarantee provider-side revocation.

A saved rejection warning on Dashboard opens Providers at its exact connection. For an
unconnected **Codex plan**, tap the row to start sign-in. For a connected Codex plan, choose
**Reconnect** if needed. Tap an unconnected **Cursor plan** row to sign in to its dashboard,
or choose **Sign in again** for a connected session. Reporting rows that use a key keep
their key editor. The warning records a past rejection. Review the row's current status
before changing it.

WardPulse clears the warning automatically after it saves a fresh report from the replacement
for that same connection. Reconnecting alone, choosing **Disconnect** or **Remove**, or opening
the warning and returning to Dashboard leaves it visible. Use its **X** on Dashboard to dismiss
it manually. The replacement can show a new warning if it is later rejected.

## Budget limits and alert thresholds

The **bell icon** opens **Alert thresholds**. For a plan connection, set a shared Plan
threshold or separate thresholds for its reported windows. Choose a preset or
**Custom % left** to enter a whole number from **0 to 100**. Reporting periods need a limit
under the **piggy-bank icon's** **Budget limits** before their percentage threshold is available.
Both dialogs list only the periods a connection reports: OpenAI Platform reporting and Cursor
Team offer **Today**, **Week** and **Month**, while Anthropic Organization reporting offers
**Week** and **Month**. A limit or threshold saved for another period stays saved but unused.
Saved limits stay available when you reopen the editor, even before spend is reported.
Dashboard shows **Local cap: Configured · Awaiting report** for that connection and period
until its amount and reporting currency can be shown. Missing spend stays unknown, so a
saved limit alone does not supply a percentage, remaining amount or threshold alert.

These are WardPulse settings; they do not change your provider's plan or billing limits.
Follow the [Dashboard examples](/guide/dashboard#set-budget-limits-and-alert-thresholds).

## Keep credentials private

WardPulse stores credentials encrypted on this phone and uses them to authenticate requests
directly to their provider. Credentials are not sent to a WardPulse server or the watch.
Enter them only in the matching sign-in page or credential field, never in an issue or screenshot.

If you need help, [report an issue](/guide/report-an-issue) with the visible connection name
and message, without sharing the credential.
