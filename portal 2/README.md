# DWC Foundational Class portal

Connected to Supabase project `aokqmzyoowrweqfeovnc` on 3 December 2026. All 17 sessions (00–16) are loaded, initially closed. The owner email is enrolled as facilitator; no real learner accounts or responses have been added.

## Implemented

Email magic-link/code sign-in, enrolment, server-controlled releases, online drafts and submissions, per-question marking, private marking drafts, returned feedback, revision history, attendance and teaching reviews. Learners see only their own records. Session 01 has mark limits 3/3/2/2; other sessions 3/2/3/2. Ghana time is used for deadlines.

Five database tables have RLS enabled and direct client privileges revoked. Security-definer RPCs with fixed search paths enforce verified active membership, ownership, roles, release rules, input validation and optimistic revisions. Only the public publishable key is bundled; there is no service-role key or account password in the application. Questions are fetched after authorisation and excluded from static deployment assets.

Database migrations 001–004 were applied in order. Migration 005 (`database/005_learner_response.sql`) adds learner Accept score / Contest a mark, records the marker's name on returned feedback, and lets a facilitator reopen returned marking; it only replaces `fc_session` and `fc_write`, so it is safe to run once on the live database. `database/verify_005.sql` checks it and rolls back its test data. Migration 003 corrects roster filtering; 004 restores Unicode source text and rejects null/negative revisions. Do not rerun initial creation/seeding against an existing database. `preview/` preserves the old browser-only demonstration for regression checks; it is not deployed.

## Dashboards and leaderboard (migration 009)

`database/009_dashboards.sql` adds one read-only function, `fc_dashboard()`; run it once after 008. Learners land on **My progress**: running total, rank, sessions counted, attendance, the top 5 of the leaderboard and their own rank. Teachers and the admin land on **Dashboard**: the full leaderboard, a per-session summary and a learner-by-session score grid. Only scores the learner has accepted count towards totals and ranks; dropped learners leave the ranking but keep their records. `database/verify_009.sql` checks it and rolls back its test data.

## Teacher assignment (migration 010)

`database/010_assign_teachers.sql` adds `fc_members.teacher`. The admin assigns each learner to a teacher on the People page, or moves all of one teacher's learners at once. A teacher then sees and marks only their own learners (roster, session view, register, dashboard grid). Unassigned learners are visible to the admin only. Marks stay with the teacher who returned them. `fc_write` and `fc_manage` keep their earlier rules: 010 moves them to `fc_private.write_core` / `manage_core` behind a thin checking layer. `database/verify_010.sql` checks it and rolls back. The older `verify_008.sql` and `verify_009.sql` assume teachers see every learner, so run them only before 010.

## Teaching reviews per teacher (migration 011)

`database/011_teacher_reviews.sql` (run after 010) gives every teacher and admin their own teaching review per session and meeting date (`fc_teaching_reviews`). The admin sees each teacher's review read-only, with their name, and can ask a question that the teacher answers on their Teaching review page (`fc_review_inbox`). Existing shared reviews are copied to the staff member named in them; `fc_reviews` is left untouched. `database/verify_011.sql` checks it and rolls back.

## Marking audit trail (migration 012)

`database/012_marking_trail.sql` (run after 011) adds `fc_marking_log`, an append-only log written by a trigger on `fc_responses`: started, submitted, marking draft saved, returned, revision requested, contested, reopened and accepted, each with the time and the person. The admin reads it on a learner's marking page through `fc_marking_trail`; teachers and learners cannot. Earlier work is filled in from the history kept on each response; marking drafts and reopen times from before 012 were never stored. `database/verify_012.sql` checks it and rolls back.

## Archive or delete a learner (migration 013)

`database/013_archive_or_delete.sql` (run after 012) gives the admin two ways to drop a learner on the People page. **Drop and archive** (`drop_learner`, unchanged since 006) stops access, keeps every record, and can be reversed with Reinstate. **Drop totally** (`delete_learner`) permanently deletes the learner's profile, responses, marks, marking trail, attendance rows, selected releases and sign-in account; the admin must type the learner's email address to confirm. An archived learner can also be deleted later. Text a teacher typed in a teaching review is not searched. `database/verify_013.sql` checks it and rolls back.

## Course content (migration 014)

`database/014_course_content.sql` (run after 013) adds the **Course content** page. The admin uploads PDF, Word or PowerPoint files (up to 50 MB) for each session, for learners or for teachers only. Any teacher or the admin opens a session's content to the class. A learner can see and download the files only once marked present, late or excused at any meeting of that session; absent or not yet marked means locked. Files sit in the private Supabase Storage bucket `course-content`, whose policies apply the same rule, so do not commit course files to this public repository. `database/verify_014.sql` checks it and rolls back.

## Learner directory (migration 015)

`database/015_learner_directory.sql` (run after 014) adds the admin-only **Learner directory**: a searchable table (name, date of birth, age, phone, email, teacher, attendance, total score) with a profile page for each learner. Dates of birth and phone numbers live in their own table, `fc_learner_details`, which no teacher view reads; `fc_directory` refuses everyone but the admin. Learners add their own under **My details**, and the admin can fill in or correct them. Archiving keeps them and permanent deletion removes them. Never commit real learner details: this repository is public. `database/verify_015.sql` checks it and rolls back.

## Login activity (migration 016)

`database/016_login_activity.sql` (run after 015) adds the admin-only **Login activity** page: when each learner was last on the portal, their visits, code sign-ins and approximate time, with a list of visits for each learner. While a learner has the portal on screen and has used it in the last five minutes, the page calls `fc_visit_beat` once a minute; the server's clock sets the times and one call adds at most 90 seconds. Only learners are logged, and no pages, device or location are stored. Learners are told on the sign-in page, in a notice on My progress, under My details and in the footer. Archiving keeps the log and permanent deletion removes it. `database/verify_016.sql` checks it and rolls back.

## Feedback box (migration 017)

`database/017_feedback_box.sql` (run after 016) adds a **Give feedback** button at the bottom right for learners and teachers: a free text box with an optional bug, suggestion or question label. It is about the portal or the class, separate from marking feedback and teaching-review questions. Everything goes to the admin's **Feedback box** page, where the admin replies, assigns it to a teacher or another learner to answer, or marks it as done. Only the writer, the admin and the person it is assigned to now can see it. Learners never see each other's names in it, or the name of a teacher who wrote it; teachers and the admin see names. Each person can send 20 a day. Archiving a learner keeps their feedback and permanent deletion removes it. Run the SQL before publishing the page: the portal calls `fc_feedback` when it loads. `database/verify_017.sql` checks it and rolls back.

## Automatic saving of answers

While an assignment is open, a learner's answers save two seconds after they stop typing, at least every 15 seconds while they type, and when they leave the page. Until the server has them, a copy stays in that browser (`fc-answers:` in local storage); it is put back the next time the assignment opens and removed once saved or on signing out. If the assignment changed on another device in the meantime, nothing is overwritten and the unsaved text is shown to copy.

## Next class (migration 018)

`database/018_next_class.sql` (run after 017) adds the **Next class** card with the Google Meet link. The admin sets the usual weekday, time and link on the Dashboard; the date moves on by itself. One class can be moved, or marked as to be confirmed. Everyone enrolled can read it. Run the SQL before publishing the page: the portal calls `fc_next_class` when it loads. `database/verify_018.sql` checks it and rolls back.

## Backup (migration 019)

`database/019_backup.sql` (run after 018) adds the admin-only **Backup** page: a JSON backup of every portal record, a CSV of answers, marks and attendance for reading, and a restore that first shows what is missing. Restoring only adds missing records; it never changes or removes existing ones. Uploaded course files and sign-in accounts are not in the backup (an account is made again at the next sign-in). After losing the whole database, run 001-021 on a new project, sign in as the admin and restore the file. A new table must be added to `fc_backup` and `fc_private.put_back`. Never commit a backup: this repository is public. `database/verify_019.sql` checks it and rolls back.

## Marking guide (migration 020)

`database/020_marking_guides.sql` (run after 019) adds `fc_marking_guides`, one marking rubric per session, shown beside each answer on the marking page. Only teachers and the admin can read it, through `fc_marking_guide`; learners are refused and nothing they load contains it. The rubric text is loaded by a private script and must never be committed: this repository is public. Run the SQL before publishing the page, because the portal calls `fc_marking_guide` whenever staff open a session. The backup includes the guides, and backups taken before 020 still restore. Each guide is JSON: `general` and `afterwards` (lists of notes) and `questions` (four of `marks`, `criteria`, `answer`, `notes`). `database/verify_020.sql` checks it and rolls back.

## Reminder emails (migration 021)

`database/021_emails.sql` (run after 020) adds the admin-only **Reminder emails** page and four learner emails: welcome, assignment open, deadline near (last 24 hours, only if not handed in) and feedback ready (without the marks). They start switched off, and the admin must send a test before turning them on. Turning them on does not email about assignments already open or feedback already returned. Every five minutes the database (`pg_cron`) looks for emails that are due and calls the Supabase Edge Function `class-emails` (`functions/class-emails/index.ts`), which sends them through the class Gmail. Nothing goes out between 9 pm and 7 am Ghana time, and each email is recorded so that it goes once. The email log is not in the backup, and restoring records emails nobody about old work.

To set up: run the SQL; create the function `class-emails` in Supabase with **Verify JWT off**; add the function secrets `GMAIL_USER` and `GMAIL_APP_PASSWORD` (a Google app password, which needs 2-Step Verification); publish the page; then send a test. Never commit the app password or a learner's address: this repository is public. `database/verify_021.sql` checks the database part and rolls back, and `npm test` checks the emails' wording and error handling.

## Validation

`npm test` verifies the original course/model regression cases. `npm run build` creates the three-file static deployment. `database/verify.sql` was run successfully in Supabase, using temporary test identities under the authenticated database role and rolling back all test data. It exercises release restrictions, learner isolation, private feedback and reviews, rubric bounds, stale writes, revisions and unenrolled-user rejection. Anonymous HTTP calls to tables and the catalogue returned 401/42501. Local browser QA verified the real sign-in screen.

Real email delivery and a full browser sign-in/submission workflow have not yet been verified. Database-role tests do not replace those launch checks.

## Remaining launch setup

1. Configure a production email sender (custom SMTP). The current Supabase default sender is limited to project-team emails.
2. Decide the learner hosting/access route: this Site remains owner-private and its outer ChatGPT gate conflicts with email-only learner access. Do not change the audience silently.
3. Verify sign-in with two enrolled test learners, submission across devices, facilitator marking and returned feedback through the actual browser.
4. Enrol the real learner roster and release the relevant session.

The Supabase Site URL is configured to the current hosted portal root. Update it and permitted redirects if hosting changes. No assignment or attendee information should be sent in email links.

## Development

Run `npm ci --ignore-scripts --cache /tmp/foundclass-npm-cache`, `npm test`, then `npm run build`. Only `.openai/hosting.json` and `dist/` belong in the deployment archive. Account credentials must stay outside the source repository and deployment.
