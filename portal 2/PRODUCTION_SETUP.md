# Preparing the live learner portal

The owner has chosen Google Meet for live teaching and email sign-in for assignments. There is no existing church or school learning platform. The prototype establishes the screens, questions and workflow; it is not yet ready to collect actual learner information.

## Proposed implementation

Use an email one-time code or magic-link service with a shared database and server-enforced membership permissions. Supabase Auth and Postgres are a candidate for these functions, subject to the owner’s account setup and current service costs. Its official documentation describes [email passwordless sign-in](https://supabase.com/docs/guides/auth/auth-email-passwordless) and [row-level access policies](https://supabase.com/docs/guides/database/postgres/row-level-security). An email entered into a form alone must never establish a learner’s identity.

The Sites preview uses its own owner access. Before choosing production hosting, confirm that the selected host supports the required email authentication flow. Do not assume that making this static preview accessible to learners adds authentication or shared storage.

## Data and permissions

| Record | Learner access | Facilitator access |
| --- | --- | --- |
| Enrolment | Own profile and membership | Manage course membership |
| Session and assignment | Released sessions for that enrolled learner | Draft, revise and release content |
| Release rules | Effective access only | Closed, all, selected learner or scheduled |
| Responses and submission versions | Own answers; edit while draft or revision permitted | Read submissions; request revisions |
| Marking drafts | None | Save question marks and feedback privately |
| Returned feedback | Own returned marks and feedback | Return feedback and retain history |
| Attendance | No class register access | Record by session, meeting date and learner |
| Teaching reviews | None | Record and update private reflections |

Enforce all rows and mutations on the server/database using the authenticated user ID. A facilitator role must be assigned by the course owner, never by the browser. Confirm membership and release status on every draft save and submission. Use server timestamps for release, deadlines and submissions; display Africa/Accra time. Preserve submitted answers as versions, and return only published feedback to learners.

## Remaining setup

1. Create or select the course owner’s authentication/database project and production host. Confirm the expected class size and service costs before any paid commitment. The owner should handle account terms and credential entry through the provider’s normal interface.
2. Configure the sender and verified email sign-in flow, authorised redirect URLs and course membership. Keep service secrets on the server.
3. Implement and migrate the data model above; replace browser-local storage and remove the preview role selector from production.
4. Test with a facilitator and two separate learner email accounts. Verify that each learner can see only their own answers and returned feedback, cannot view unreleased questions, and cannot access marking drafts, attendance or teaching reviews.
5. Test scheduled and selected releases, drafts across devices, submission confirmation, revision history, interrupted connections and mobile use. Keep backups and verify a restore before relying on the service for coursework.
6. Load Session 1, rehearse with sample submissions, then enrol the real class. Set its meeting time, release time, deadline and feedback date. Do not invite learners to the prototype as a substitute.

No account subscription, real learner enrolment, email delivery or production database has been configured in this revision.

## Current decision — 3 December 2026

The owner requires email-only sign-in and needs help setting up a Supabase account/project. No project URL, publishable key, account or SMTP sender has yet been supplied. Do not treat email login or shared storage as implemented.

The complete 17-session preview is now prepared and tested. Its content source is `dist/assignments.json`; its browser-local role switch and state model remain demonstration-only.

Next setup sequence:
1. Owner signs into or creates a Supabase account and creates a project named Foundational Class. Owner keeps the generated database password privately. No paid commitment is authorised.
2. Obtain the project URL and publishable key (not a service-role key or database password). Confirm a production email sender; Supabase's default sender must not be assumed suitable for arbitrary learner addresses.
3. Implement enrolments, assignments/release rules, response/version records, separate private marking and published feedback, attendance and teaching reviews with row-level permissions and server-validated writes. Import all 17 assignments behind those permissions.
4. Connect email codes and remove the role selector in production. Unconfigured or failed live connections must not fall back to sample/local storage.
5. Resolve hosting: the private Sites ChatGPT gate is incompatible with the owner's requirement. Do not widen the current audience automatically. Use a learner-compatible host or obtain a specific access decision once the secured service is testable.
6. Perform facilitator/two-learner, unreleased-question, private-feedback, mobile, cross-device and recovery checks before opening enrolment.

Official implementation references:
- https://supabase.com/docs/guides/auth/auth-email-passwordless
- https://supabase.com/docs/guides/database/postgres/row-level-security
- https://supabase.com/docs/guides/auth/auth-smtp
