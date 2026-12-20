-- 009: dashboards and leaderboard (owner's update list, item 4).
-- Run once, after 008. It only adds one read-only function, fc_dashboard(); no tables or data change.
--
-- What counts towards the running total:
--   * Owner's decision (20 Dec 2026): a session's score counts only once the learner has pressed Accept score.
--     It is then the sum of that returned mark's per-question scores. Marking drafts, marks still awaiting the
--     learner's answer and contested marks do not count yet ('awaitingAccept' lists them for the learner and staff).
--   * The leaderboard ranks current learners (active, not dropped) by running total. Equal totals share a rank.
--
-- Who sees what:
--   * Learners: their own progress and scores, the top 5 of the leaderboard (name and total only), and their own rank.
--   * Teachers and the admin: every learner's progress, per-session scores, attendance and the full leaderboard.
--     A learner's accept/contest status is only included for the admin and the teacher who marked that work (as in 007).
begin;

create or replace function public.fc_dashboard() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); staff boolean:=fc_private.is_staff(m.role); result jsonb;
begin
 with sess as (
  select s.id, s.content->>'title' title, s.release,
   coalesce((select sum((q->>'marks')::numeric) from jsonb_array_elements(s.content->'questions') q),0) maxmarks
  from public.fc_sessions s
 ), learners as (
  select email,name,active,dropped_at is not null dropped from public.fc_members where role='learner'
 ), cells as (
  select l.email, s.id session, s.title, s.maxmarks, fc_private.is_open(s.release,l.email) open,
   r.data->>'status' status, r.data ? 'submittedAt' submitted, coalesce((r.data->>'late')::boolean,false) late,
   case when jsonb_typeof(r.data->'published')='object' then
    (select coalesce(sum(case when jsonb_typeof(x)='number' then (x#>>'{}')::numeric else 0 end),0) from jsonb_array_elements(r.data->'published'->'scores') x) end shown,
   case when r.data->>'status'='returned' and r.data->'learnerResponse'->>'status'='accepted' and jsonb_typeof(r.data->'published')='object' then
    (select coalesce(sum(case when jsonb_typeof(x)='number' then (x#>>'{}')::numeric else 0 end),0) from jsonb_array_elements(r.data->'published'->'scores') x) end score,
   r.data->'learnerResponse'->>'status' response, r.data->'published'->'markedBy' markedby
  from learners l cross join sess s left join public.fc_responses r on r.session_id=s.id and r.email=l.email
 ), att as (
  select key email, count(*) filter (where value->>'status' in ('present','late')) attended,
   count(*) filter (where value->>'status' in ('present','late','absent','excused')) meetings
  from public.fc_attendance a, jsonb_each(a.data) where jsonb_typeof(value)='object' group by key
 ), totals as (
  select l.email,l.name,l.active,l.dropped,
   coalesce(sum(c.score),0) total, coalesce(sum(c.maxmarks) filter (where c.score is not null),0) outof,
   count(*) filter (where c.score is not null) accepted, count(*) filter (where c.status='returned' and c.score is null) awaiting, count(*) filter (where c.submitted) submitted,
   count(*) filter (where c.open or c.submitted) released,
   coalesce(max(a.attended),0) attended, coalesce(max(a.meetings),0) meetings
  from learners l join cells c on c.email=l.email left join att a on a.email=l.email group by l.email,l.name,l.active,l.dropped
 ), ranked as (
  select t.*, case when t.active and not t.dropped then rank() over (partition by (t.active and not t.dropped) order by t.total desc) end place
  from totals t
 )
 select jsonb_build_object(
  'role',m.role,
  'courseMax',(select sum(maxmarks) from sess),
  'sessionCount',(select count(*) from sess),
  'classSize',(select count(*) from ranked where place is not null),
  'me',case when m.role='learner' then (select jsonb_build_object('total',total,'outOf',outof,'accepted',accepted,'awaitingAccept',awaiting,'submitted',submitted,
     'released',released,'attended',attended,'meetings',meetings,'rank',place) from ranked where email=m.email) end,
  'mySessions',case when m.role='learner' then (select coalesce(jsonb_agg(jsonb_build_object('session',session,'title',title,'max',maxmarks,
     'open',open,'status',status,'submitted',submitted,'late',late,'score',score,'returnedScore',case when status='returned' then shown end,'response',response) order by session),'[]') from cells where email=m.email) end,
  'leaderboard',(select coalesce(jsonb_agg(case when staff then jsonb_build_object('rank',place,'name',name,'email',email,'total',total,'outOf',outof,'accepted',accepted)
     else jsonb_build_object('rank',place,'name',name,'total',total,'you',email=m.email) end order by place,name),'[]')
   from ranked where place is not null and (staff or place<=5)),
  'learners',case when staff then (select coalesce(jsonb_agg(jsonb_build_object('email',t.email,'name',t.name,'active',t.active,'dropped',t.dropped,
     'rank',t.place,'total',t.total,'outOf',t.outof,'accepted',t.accepted,'awaitingAccept',t.awaiting,'submitted',t.submitted,'released',t.released,
     'attended',t.attended,'meetings',t.meetings,
     'sessions',(select jsonb_object_agg(c.session,jsonb_build_object('status',c.status,'submitted',c.submitted,'late',c.late,'score',c.score,'returnedScore',case when c.status='returned' then c.shown end,'max',c.maxmarks,
        'response',case when m.role='admin' or c.markedby->>'email'=m.email then c.response end)) from cells c where c.email=t.email))
     order by t.place nulls last,t.name),'[]') from ranked t) end,
  'sessions',case when staff then (select coalesce(jsonb_agg(jsonb_build_object('session',s.id,'title',s.title,'max',s.maxmarks,
     'mode',s.release->>'mode',
     'submitted',(select count(*) from cells c join learners l on l.email=c.email where c.session=s.id and c.submitted and l.active and not l.dropped),
     'accepted',(select count(*) from cells c join learners l on l.email=c.email where c.session=s.id and c.score is not null and l.active and not l.dropped),
     'returned',(select count(*) from cells c join learners l on l.email=c.email where c.session=s.id and c.status='returned' and l.active and not l.dropped),
     'awaiting',(select count(*) from cells c join learners l on l.email=c.email where c.session=s.id and c.status='submitted' and l.active and not l.dropped),
     'average',(select round(avg(c.score),1) from cells c join learners l on l.email=c.email where c.session=s.id and c.score is not null and l.active and not l.dropped))
     order by s.id),'[]') from sess s) end
 ) into result;
 return result;
end $$;

revoke all on function public.fc_dashboard() from public, anon;
grant execute on function public.fc_dashboard() to authenticated;
commit;
