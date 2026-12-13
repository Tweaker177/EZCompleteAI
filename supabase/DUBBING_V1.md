# Dubbing V1 deployment and validation

Dubbing spans this repository and the private `ezcompleteui-functions` repository. The app submits one target language per job. Audio and video inputs are converted to mono 16 kHz PCM; the server deliverable is a FLAC audio file. When the input was a video, the app retains the source video on-device per job and rebuilds the video under the hood by muxing the dubbed audio into it, so a video in gives a video out; a job whose source video is not on the device plays as audio. Finished dubs play in the app's inline player, not Quick Look. The current maximum input is 10 minutes.

## Deployment order

1. Test against a separate staging Supabase project and ElevenLabs workspace. Apply `migrations/20261208000000_dubbing_v1.sql` to the intended database using its normal migration process. The migration expects the existing `subscriptions`, `coin_transactions`, and `ez_usage_log` tables.
2. Deploy `ez-dubbing` from the corresponding branch of `ezcompleteui-functions` to the same staging project. The function verifies the caller with Supabase Auth; the service-role key and `ELEVENLABS_API_KEY` must remain in server-side secrets. Confirm that the provider key has Dubbing V1 access.
3. Verify the provider's actual signed FLAC output URL against `download.ts`. Its current `storage.googleapis.com/eleven-dubbing/` allowlist must be confirmed with a real staging dub before deployment; do not weaken URL validation or follow arbitrary redirects to make a test pass.
4. Build both the Xcode app and Theos package and test on devices before releasing. Merge/deploy production changes only after staging succeeds. Merging the functions repository into main triggers its deploy workflow, so apply the production migration before merging that PR.

## Billing and recovery

The server verifies the PCM sample count, reserves `ceil(duration_ms * 125 / 60000)` coins per job, and records a debit atomically. Failed jobs are refunded only when the server identifies a definitive failure. The app stores the job ID and upload locally before submission and reuses them after an interrupted response. A provider timeout can leave a job in `submitting` or `unknown`; it must not be blindly resubmitted or automatically refunded while its provider outcome is uncertain. Operators should investigate unresolved jobs against ElevenLabs using the stored reference.

Status requests advance jobs, reconcile ambiguous submissions, and save completed output. The library request alone does not poll or advance jobs; users must tap a job to refresh it. Outputs are stored privately and retrieved using an owner-checked, short-lived signed URL.

## Staging checklist

- Run the Deno tests in `supabase/functions/ez-dubbing` in the functions repository. Build the app with both supported build systems.
- Confirm signed-out requests fail, users cannot read another user's jobs or output, and clients cannot execute the settlement RPCs directly.
- Dub a known one-minute clip and verify a 125-coin debit, provider model `dubbing_v1`, successful download, and the usage ledger. Test 30 seconds (63 coins) and one sample beyond one minute (126 coins), as well as insufficient balance.
- Test interruption before and after submission, replay of the same job ID, changed input with the same ID, concurrent status calls, provider rejection, provider failure, and an ambiguous provider timeout. Check that a successful request cannot be charged twice and that a definitive failure is refunded only once.
- Verify actual provider output host and path; test malformed and oversized audio, denied download URLs, and output storage errors. Confirm unresolved jobs are visible to operators and have a documented manual reconciliation procedure before enabling this feature for customers.
