-- 010: the admin assigns learners to teachers (owner's update list, item 9).
-- Run once, after 009. It keeps every learner, submission, mark, attendance register and review.
--
-- What it changes:
--   * fc_members gains a 'teacher' column: the teacher a learner is assigned to. Only the admin sets it; teachers don't pick.
--   * A teacher sees and marks only the learners assigned to them: the roster (fc_people), the session view
--     (fc_session), the attendance register and the dashboard's learner grid. Unassigned learners are visible to the admin only.
--   * The admin can move one learner, or all of one teacher's learners at once (e.g. while that teacher is away).
--   * Marks stay with the teacher who returned them. After a learner is moved, their earlier marker can still see that
--     marked piece of work and answer a contest on it; new work goes to the new teacher.
--   * Saving an attendance register or a "selected learners" release only changes the rows for the learners that
--     teacher can see; other teachers' rows are kept.
--   * Unchanged: the leaderboard still lists the whole class for every teacher (names and totals); release mode
--     (closed / all / scheduled) is still shared by the whole class.
-- fc_write and fc_manage keep their 008/007 rules: this migration moves those bodies to fc_private and puts a
-- thin checking layer in front of them, so nothing in the earlier rules is retyped.
begin;

alter table public.fc_members add column if not exists teacher text references public.fc_members(email);
alter table public.fc_members drop constraint if exists fc_members_teacher_learner;
alter table public.fc_members add constraint fc_members_teacher_learner check (teacher is null or role='learner');

-- Can this staff member see this learner? The admin sees everyone; a teacher sees their assigned learners.
create or replace function fc_private.sees(m public.fc_members,p_learner text) returns boolean language sql stable security definer set search_path='' as $$
 select m.role='admin' or (m.role='teacher' and exists(select 1 from public.fc_members where email=p_learner and role='learner' and teacher=m.email))
$$;

-- Keep the 008 and 007 bodies, renamed, behind the new checks.
do $$ begin
 if to_regprocedure('fc_private.write_core(text,text,jsonb,integer)') is null then
  alter function public.fc_write(text,text,jsonb,integer) set schema fc_private;
  alter function fc_private.fc_write(text,text,jsonb,integer) rename to write_core;
 end if;
 if to_regprocedure('fc_private.manage_core(text,jsonb)') is null then
  alter function public.fc_manage(text,jsonb) set schema fc_private;
  alter function fc_private.fc_manage(text,jsonb) rename to manage_core;
 end if;
end $$;

-- Session view: a teacher gets only their learners (plus any work they themselves marked for a learner who has since moved).
create or replace function public.fc_session(p_session text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); staff boolean:=fc_private.is_staff(m.role); s public.fc_sessions; state jsonb; people jsonb; responses jsonb; att jsonb; rev jsonb; allowed boolean; mine text[];
begin
 select * into s from public.fc_sessions where id=p_session; if not found then raise exception 'Unknown session';end if;
 allowed:=staff or fc_private.is_open(s.release,m.email) or exists(select 1 from public.fc_responses where session_id=p_session and email=m.email and data ? 'submittedAt');
 if m.role='admin' then select array_agg(email) into mine from public.fc_members where role='learner';
 elsif m.role='teacher' then select array_agg(email) into mine from public.fc_members l where l.role='learner' and (l.teacher=m.email
   or exists(select 1 from public.fc_responses r where r.session_id=p_session and r.email=l.email and r.data->'published'->'markedBy'->>'email'=m.email));
 else mine:=array[m.email]; end if;
 mine:=coalesce(mine,'{}');
 select coalesce(jsonb_agg(jsonb_build_object('id',l.email,'email',l.email,'name',l.name,'active',l.active,'dropped',l.dropped_at is not null,'droppedAt',l.dropped_at)
   ||case when staff then jsonb_build_object('teacher',l.teacher,'teacherName',t.name,'assignedToMe',l.teacher=m.email) else '{}'::jsonb end order by l.name),'[]') into people
 from public.fc_members l left join public.fc_members t on t.email=l.teacher where l.role='learner' and l.email=any(mine);
 select coalesce(jsonb_object_agg(email,
 (case when m.role='admin' or (staff and data->'published'->'markedBy'->>'email'=m.email) then data
  when staff then data-'learnerResponse'-'responseHistory' else jsonb_build_object('status',data->'status','answers',data->'answers','published',data->'published','history',data->'history','submittedAt',data->'submittedAt','late',data->'late','learnerResponse',data->'learnerResponse') end)
 || jsonb_build_object('revision',revision)),'{}') into responses from public.fc_responses where session_id=p_session and email=any(mine);
 if staff then
 select coalesce(jsonb_object_agg(meeting::text,jsonb_build_object('rows',(select coalesce(jsonb_object_agg(key,value),'{}') from jsonb_each(data) where key=any(mine)),'revision',revision)),'{}') into att from public.fc_attendance where session_id=p_session;
 select coalesce(jsonb_object_agg(meeting::text,data||jsonb_build_object('revision',revision)),'{}') into rev from public.fc_reviews where session_id=p_session;
 end if;
 state:=jsonb_build_object('release',case when staff then s.release||jsonb_build_object('selected',(select coalesce(jsonb_agg(x),'[]') from jsonb_array_elements_text(s.release->'selected') x where x=any(mine)))
   else jsonb_build_object('mode',case when fc_private.is_open(s.release,m.email) then 'all' else 'closed' end,'selected','[]'::jsonb,'openAt',s.release->>'openAt','dueAt',s.release->>'dueAt') end,
 'revision',s.revision,'people',people,'submissions',responses,'attendance',coalesce(att,'{}'),'reviews',coalesce(rev,'{}'));
 return jsonb_build_object('assignment',case when allowed then s.content else jsonb_build_object('session',s.id,'title',s.content->>'title','questions','[]'::jsonb) end,'state',state);
end $$;

-- Writes: check the teacher's reach, merge shared registers, then hand over to the 008 rules.
create or replace function public.fc_write(p_session text,p_action text,p_data jsonb,p_revision integer default 0) returns jsonb
language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); e text; marker text; kept jsonb; rows jsonb; v jsonb; day date;
begin
 if p_data is null or jsonb_typeof(p_data)<>'object' or length(p_data::text)>50000 then raise exception 'Invalid request';end if;
 if fc_private.is_staff(m.role) then
  if p_action in ('grade','reopen') then
   e:=lower(p_data->>'email');
   select r.data->'published'->'markedBy'->>'email' into marker from public.fc_responses r where r.session_id=p_session and r.email=e;
   if not fc_private.sees(m,e) and marker is distinct from m.email then
    raise exception 'This learner is not assigned to you. Ask the admin if you should mark their work.' using errcode='42501';end if;
  elsif p_action='attendance' then
   if jsonb_typeof(p_data->'rows') is distinct from 'object' then raise exception 'Invalid attendance';end if;
   for e in select key from jsonb_each(p_data->'rows') loop
    if not fc_private.sees(m,e) then raise exception 'You can only take the register for learners assigned to you.' using errcode='42501';end if;
   end loop;
   begin day:=(p_data->>'date')::date; exception when others then raise exception 'Invalid attendance'; end;
   select data into kept from public.fc_attendance where session_id=p_session and meeting=day;
   p_data:=p_data||jsonb_build_object('rows',coalesce(kept,'{}')||(p_data->'rows'));
  elsif p_action='release' and m.role='teacher' and jsonb_typeof(p_data->'selected')='array' then
   for e in select jsonb_array_elements_text(p_data->'selected') loop
    if not fc_private.sees(m,e) then raise exception 'You can only release work to learners assigned to you.' using errcode='42501';end if;
   end loop;
   -- Keep other teachers' selected learners.
   select coalesce(jsonb_agg(x),'[]') into kept from public.fc_sessions s, jsonb_array_elements_text(s.release->'selected') x where s.id=p_session and not fc_private.sees(m,x);
   p_data:=p_data||jsonb_build_object('selected',kept||(p_data->'selected'));
  end if;
 end if;
 return fc_private.write_core(p_session,p_action,p_data,p_revision);
end $$;

-- Roster: the admin sees every learner with their teacher; a teacher sees only their learners.
create or replace function public.fc_people() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); learners jsonb; staff jsonb;
begin
 if not fc_private.is_staff(m.role) then raise exception 'Teacher or admin access required' using errcode='42501';end if;
 select coalesce(jsonb_agg(case when m.role='admin' then
   jsonb_build_object('email',l.email,'name',l.name,'active',l.active,'addedAt',l.added_at,'addedBy',l.added_by,'droppedAt',l.dropped_at,'droppedBy',l.dropped_by,'dropReason',l.drop_reason,'history',l.history,
    'teacher',l.teacher,'teacherName',t.name,'teacherActive',t.active)
  else jsonb_build_object('email',l.email,'name',l.name,'active',l.active,'dropped',l.dropped_at is not null,'teacher',l.teacher,'teacherName',t.name) end order by l.name),'[]')
 into learners from public.fc_members l left join public.fc_members t on t.email=l.teacher where l.role='learner' and (m.role='admin' or l.teacher=m.email);
 select coalesce(jsonb_agg(jsonb_build_object('email',s.email,'name',s.name,'role',s.role,'active',s.active,'addedAt',s.added_at,
   'learners',(select count(*) from public.fc_members l where l.teacher=s.email and l.role='learner' and l.active and l.dropped_at is null)) order by s.role,s.name),'[]')
 into staff from public.fc_members s where s.role in ('admin','teacher') and (m.role='admin' or s.active);
 return jsonb_build_object('me',jsonb_build_object('email',m.email,'name',m.name,'role',m.role),'learners',learners,'staff',staff);
end $$;

-- Admin: assign a learner to a teacher, or move all of one teacher's learners to another.
create or replace function public.fc_manage(p_action text,p_data jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); l public.fc_members; t public.fc_members; e text; tch text; src text; n integer:=0;
begin
 if p_action not in ('assign_learner','reassign_learners') then return fc_private.manage_core(p_action,p_data);end if;
 if not fc_private.is_staff(m.role) then raise exception 'Teacher or admin access required' using errcode='42501';end if;
 if m.role<>'admin' then raise exception 'Only the admin assigns learners to teachers' using errcode='42501';end if;
 if p_data is null or jsonb_typeof(p_data)<>'object' or length(p_data::text)>5000 then raise exception 'Invalid request';end if;
 tch:=nullif(lower(trim(coalesce(p_data->>'teacher',''))),'');
 if tch is not null then
  select * into t from public.fc_members where email=tch;
  if t.email is null or t.role not in ('teacher','admin') or not t.active then raise exception 'Choose an active teacher';end if;
 end if;
 if p_action='assign_learner' then
  e:=lower(trim(coalesce(p_data->>'email','')));
  select * into l from public.fc_members where email=e;
  if l.email is null or l.role<>'learner' then raise exception 'Choose an enrolled learner';end if;
  if l.teacher is distinct from tch then
   update public.fc_members set teacher=tch where email=e;
   perform fc_private.log(e,'assigned',m.email,jsonb_build_object('from',l.teacher,'to',tch));
  end if;
 else
  src:=lower(trim(coalesce(p_data->>'from','')));
  if tch is null then raise exception 'Choose the teacher who will take over';end if;
  if src=tch then raise exception 'Choose a different teacher';end if;
  for l in select * from public.fc_members where role='learner' and teacher=src loop
   update public.fc_members set teacher=tch where email=l.email;
   perform fc_private.log(l.email,'assigned',m.email,jsonb_build_object('from',src,'to',tch,'bulk',true));
   n:=n+1;
  end loop;
  if n=0 then raise exception 'That teacher has no learners to move';end if;
 end if;
 return public.fc_people();
end $$;

-- Dashboard (009): a teacher's learner grid and session counts cover only their learners. The leaderboard is unchanged.
create or replace function public.fc_dashboard() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); staff boolean:=fc_private.is_staff(m.role); result jsonb;
begin
 with sess as (
  select s.id, s.content->>'title' title, s.release,
   coalesce((select sum((q->>'marks')::numeric) from jsonb_array_elements(s.content->'questions') q),0) maxmarks
  from public.fc_sessions s
 ), learners as (
  select email,name,active,dropped_at is not null dropped,(m.role<>'teacher' or teacher=m.email) mine from public.fc_members where role='learner'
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
     order by t.place nulls last,t.name),'[]') from ranked t where t.email in (select email from learners where mine)) end,
  'sessions',case when staff then (select coalesce(jsonb_agg(jsonb_build_object('session',s.id,'title',s.title,'max',s.maxmarks,
     'mode',s.release->>'mode',
     'submitted',(select count(*) from cells c join learners l on l.email=c.email where c.session=s.id and c.submitted and l.active and not l.dropped and l.mine),
     'accepted',(select count(*) from cells c join learners l on l.email=c.email where c.session=s.id and c.score is not null and l.active and not l.dropped and l.mine),
     'returned',(select count(*) from cells c join learners l on l.email=c.email where c.session=s.id and c.status='returned' and l.active and not l.dropped and l.mine),
     'awaiting',(select count(*) from cells c join learners l on l.email=c.email where c.session=s.id and c.status='submitted' and l.active and not l.dropped and l.mine),
     'average',(select round(avg(c.score),1) from cells c join learners l on l.email=c.email where c.session=s.id and c.score is not null and l.active and not l.dropped and l.mine))
     order by s.id),'[]') from sess s) end
 ) into result;
 return result;
end $$;


revoke all on all functions in schema fc_private from public,anon,authenticated;
revoke all on function public.fc_session(text),public.fc_write(text,text,jsonb,integer),public.fc_people(),public.fc_manage(text,jsonb),public.fc_dashboard() from public,anon,authenticated;
grant execute on function public.fc_session(text),public.fc_write(text,text,jsonb,integer),public.fc_people(),public.fc_manage(text,jsonb),public.fc_dashboard() to authenticated;
commit;
