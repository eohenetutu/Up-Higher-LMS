-- 006: separate admin and teacher roles.
-- Run once, after 005. It keeps every learner, submission, mark, attendance register and review.
--
-- What it changes:
--   * fc_members.role becomes 'admin', 'teacher' or 'learner'. Every existing 'facilitator' becomes 'admin'.
--   * fc_members gains record-keeping columns: added_at, added_by, dropped_at, dropped_by, drop_reason, history.
--   * Dropping a learner (admin only) turns off their sign-in and records who dropped them, when and why.
--     Their submissions, marks and attendance stay exactly as they were.
--   * A mark returned by one teacher can only be changed by that teacher or the admin.
--   * A contested mark is listed for the teacher who marked it and for every admin (fc_catalogue.contests).
--   * New functions: fc_people() (roster) and fc_manage(action, data) (enrol teachers, add learners,
--     drop / reinstate learners, rename staff). fc_enrol keeps working for adding learners.
begin;

-- Roles ------------------------------------------------------------------------------------------
alter table public.fc_members drop constraint if exists fc_members_role_check;
update public.fc_members set role='admin' where role='facilitator';
alter table public.fc_members add constraint fc_members_role_check check (role in ('admin','teacher','learner'));
alter table public.fc_members
 add column if not exists added_at timestamptz not null default now(),
 add column if not exists added_by text,
 add column if not exists dropped_at timestamptz,
 add column if not exists dropped_by text,
 add column if not exists drop_reason text check (drop_reason is null or length(drop_reason)<=500),
 add column if not exists history jsonb not null default '[]'::jsonb;

create or replace function fc_private.is_staff(p_role text) returns boolean language sql immutable set search_path='' as $$
 select p_role in ('admin','teacher')
$$;
create or replace function fc_private.log(p_email text,p_event text,p_by text,p_extra jsonb default '{}'::jsonb) returns void language sql security definer set search_path='' as $$
 update public.fc_members set history=history||jsonb_build_array(jsonb_build_object('event',p_event,'by',p_by,'at',now())||p_extra) where email=p_email
$$;

-- Catalogue: adds the staff member's contested-marks inbox ---------------------------------------
create or replace function public.fc_catalogue() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); result jsonb; contests jsonb:='[]';
begin
 select jsonb_agg(jsonb_build_object('session',s.id,'title',s.content->>'title','open',fc_private.is_open(s.release,m.email),
 'status',r.data->>'status','dueAt',s.release->>'dueAt') order by s.id) into result
 from public.fc_sessions s left join public.fc_responses r on r.session_id=s.id and r.email=m.email;
 if fc_private.is_staff(m.role) then
  -- A contest goes to the teacher who marked the work and to the admin.
  select coalesce(jsonb_agg(jsonb_build_object('session',r.session_id,'title',s.content->>'title','email',r.email,'name',p.name,
   'message',r.data->'learnerResponse'->>'message','at',r.data->'learnerResponse'->>'at','markedBy',r.data->'published'->'markedBy') order by r.data->'learnerResponse'->>'at'),'[]')
  into contests from public.fc_responses r join public.fc_sessions s on s.id=r.session_id join public.fc_members p on p.email=r.email
  where r.data->>'status'='returned' and r.data->'learnerResponse'->>'status'='contested'
   and (m.role='admin' or r.data->'published'->'markedBy'->>'email'=m.email);
 end if;
 return jsonb_build_object('user',jsonb_build_object('id',m.email,'name',m.name,'role',m.role),'sessions',coalesce(result,'[]'),'contests',contests);
end $$;

-- Session view -----------------------------------------------------------------------------------
create or replace function public.fc_session(p_session text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); staff boolean:=fc_private.is_staff(m.role); s public.fc_sessions; state jsonb; people jsonb; responses jsonb; att jsonb; rev jsonb; allowed boolean;
begin
 select * into s from public.fc_sessions where id=p_session; if not found then raise exception 'Unknown session';end if;
 allowed:=staff or fc_private.is_open(s.release,m.email) or exists(select 1 from public.fc_responses where session_id=p_session and email=m.email and data ? 'submittedAt');
 select coalesce(jsonb_agg(jsonb_build_object('id',email,'email',email,'name',name,'active',active,'dropped',dropped_at is not null,'droppedAt',dropped_at) order by name),'[]') into people
 from public.fc_members where (staff and role='learner') or (m.role='learner' and email=m.email);
 select coalesce(jsonb_object_agg(email,
 (case when staff then data else jsonb_build_object('status',data->'status','answers',data->'answers','published',data->'published','history',data->'history','submittedAt',data->'submittedAt','late',data->'late','learnerResponse',data->'learnerResponse') end)
 || jsonb_build_object('revision',revision)),'{}') into responses from public.fc_responses where session_id=p_session and (staff or email=m.email);
 if staff then
 select coalesce(jsonb_object_agg(meeting::text,jsonb_build_object('rows',data,'revision',revision)),'{}') into att from public.fc_attendance where session_id=p_session;
 select coalesce(jsonb_object_agg(meeting::text,data||jsonb_build_object('revision',revision)),'{}') into rev from public.fc_reviews where session_id=p_session;
 end if;
 state:=jsonb_build_object('release',case when staff then s.release else jsonb_build_object('mode',case when fc_private.is_open(s.release,m.email) then 'all' else 'closed' end,'selected','[]'::jsonb,'openAt',s.release->>'openAt','dueAt',s.release->>'dueAt') end,
 'revision',s.revision,'people',people,'submissions',responses,'attendance',coalesce(att,'{}'),'reviews',coalesce(rev,'{}'));
 return jsonb_build_object('assignment',case when allowed then s.content else jsonb_build_object('session',s.id,'title',s.content->>'title','questions','[]'::jsonb) end,'state',state);
end $$;

-- Writes -----------------------------------------------------------------------------------------
create or replace function public.fc_write(p_session text,p_action text,p_data jsonb,p_revision integer default 0) returns jsonb
language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); s public.fc_sessions; r public.fc_responses; d jsonb; a jsonb; v jsonb; e text; i integer; n integer; score numeric; day date; oldrev integer; marker text;
begin
 if p_revision is null or p_revision<0 then raise exception 'Invalid revision';end if;
 if p_data is null or jsonb_typeof(p_data)<>'object' or length(p_data::text)>50000 then raise exception 'Invalid request';end if;
 select * into s from public.fc_sessions where id=p_session for update;
 if not found then raise exception 'Unknown session';end if;
 if p_action in ('save','submit') then
  if m.role<>'learner' then raise exception 'Use an enrolled learner account to submit work';end if;
  if not fc_private.is_open(s.release,m.email) then raise exception 'This assignment is not open';end if;
  a:=p_data->'answers';n:=jsonb_array_length(s.content->'questions');
  if jsonb_typeof(a) is distinct from 'array' or jsonb_array_length(a)<>n then raise exception 'Answer every question';end if;
  for v in select value from jsonb_array_elements(a) loop
   if jsonb_typeof(v)<>'string' or length(v#>>'{}')>3000 then raise exception 'Answers must be text of no more than 3,000 characters';end if;
   if p_action='submit' and length(trim(v#>>'{}'))=0 then raise exception 'Complete all answers before submitting';end if;
  end loop;
  select * into r from public.fc_responses where session_id=p_session and email=m.email for update;
  if coalesce(r.revision,0)<>p_revision then raise exception 'This response changed in another window. Reload before saving.';end if;
  d:=coalesce(r.data,'{"status":"draft","history":[],"published":null,"feedbackHistory":[]}');
  if d->>'status' not in ('draft','revision_requested') then raise exception 'This response has already been submitted';end if;
  d:=d||jsonb_build_object('answers',a);
  if p_action='submit' then
   d:=d||jsonb_build_object('status','submitted','submittedAt',now(),'late',coalesce(now()>nullif(s.release->>'dueAt','')::timestamptz,false),
    'history',(d->'history')||jsonb_build_array(jsonb_build_object('answers',a,'submittedAt',now())),
    'scores','["","","",""]'::jsonb,'feedback','');
  end if;
  insert into public.fc_responses values(p_session,m.email,d,1) on conflict(session_id,email) do update set data=excluded.data,revision=fc_responses.revision+1;
 elsif p_action='respond' then
  -- A learner accepts returned marks or contests them. A contest is listed for the marker and the admin.
  if m.role<>'learner' then raise exception 'Use an enrolled learner account to respond to feedback';end if;
  select * into r from public.fc_responses where session_id=p_session and email=m.email for update;
  if not found or r.data->>'status'<>'returned' or r.data->'published' is null or jsonb_typeof(r.data->'published')<>'object' then raise exception 'There is no returned feedback to respond to';end if;
  if r.revision<>p_revision then raise exception 'This response changed in another window. Reload before saving.';end if;
  if p_data->>'choice' is null or p_data->>'choice' not in ('accept','contest') then raise exception 'Choose to accept or contest the score';end if;
  if r.data->'learnerResponse'->>'status'='accepted' then raise exception 'You have already accepted this score';end if;
  if p_data->>'choice'='contest' then
   if r.data->'learnerResponse'->>'status'='contested' then raise exception 'You have already contested this score. Your facilitator will reply.';end if;
   if length(trim(coalesce(p_data->>'message','')))=0 or length(p_data->>'message')>2000 then raise exception 'Explain which mark or answer you are contesting (up to 2,000 characters)';end if;
  end if;
  v:=jsonb_build_object('status',case when p_data->>'choice'='accept' then 'accepted' else 'contested' end,
   'message',case when p_data->>'choice'='contest' then trim(p_data->>'message') else coalesce(r.data->'learnerResponse'->>'message','') end,
   'at',now(),'returnedAt',r.data->'published'->'returnedAt','markedBy',r.data->'published'->'markedBy');
  d:=r.data||jsonb_build_object('learnerResponse',v,'responseHistory',coalesce(r.data->'responseHistory','[]')||jsonb_build_array(v));
  update public.fc_responses set data=d,revision=revision+1 where session_id=p_session and email=m.email;
 elsif not fc_private.is_staff(m.role) then raise exception 'Teacher or admin access required' using errcode='42501';
 elsif p_action='release' then
  if s.revision<>p_revision then raise exception 'Access settings changed. Reload before saving.';end if;
  if p_data->>'mode' is null or p_data->>'mode' not in ('closed','all','selected','scheduled') or jsonb_typeof(p_data->'selected') is distinct from 'array' then raise exception 'Invalid release settings';end if;
  if p_data->>'mode'='selected' and jsonb_array_length(p_data->'selected')=0 then raise exception 'Choose at least one learner';end if;
  for e in select jsonb_array_elements_text(p_data->'selected') loop
   if not exists(select 1 from public.fc_members where email=e and role='learner' and active) then raise exception 'Unknown or inactive learner';end if;
  end loop;
  if p_data->>'mode'='scheduled' and nullif(p_data->>'openAt','') is null then raise exception 'Choose a release time';end if;
  if nullif(p_data->>'dueAt','')::timestamptz<nullif(p_data->>'openAt','')::timestamptz then raise exception 'Deadline must follow release';end if;
  perform nullif(p_data->>'openAt','')::timestamptz;perform nullif(p_data->>'dueAt','')::timestamptz;
  update public.fc_sessions set release=jsonb_build_object('mode',p_data->>'mode','selected',p_data->'selected','openAt',coalesce(p_data->>'openAt',''),'dueAt',coalesce(p_data->>'dueAt','')),revision=revision+1 where id=p_session;
 elsif p_action='grade' then
  e:=p_data->>'email';select * into r from public.fc_responses where session_id=p_session and email=e for update;
  if not found or r.data->>'status'<>'submitted' then raise exception 'Choose a submitted response';end if;
  if r.revision<>p_revision then raise exception 'Response changed. Reload before marking.';end if;
  -- Once feedback has been returned, only the teacher who returned it (or the admin) may change it.
  marker:=r.data->'published'->'markedBy'->>'email';
  if m.role<>'admin' and marker is not null and marker<>m.email then raise exception 'This work was marked by %. Only they or the admin can change the marks.',coalesce(r.data->'published'->'markedBy'->>'name',marker) using errcode='42501';end if;
  a:=p_data->'scores';n:=jsonb_array_length(s.content->'questions');
  if jsonb_typeof(a) is distinct from 'array' or jsonb_array_length(a)<>n then raise exception 'Enter a score for each question';end if;
  if p_data->>'action' is null or p_data->>'action' not in ('save','return','revise') then raise exception 'Invalid marking action';end if;
  if p_data->>'feedback' is null or length(p_data->>'feedback')>4000 then raise exception 'Invalid feedback';end if;
  for i in 0..n-1 loop
   if a->>i='' and p_data->>'action'='save' then continue;end if;
   if a->>i is null or a->>i='' then raise exception 'Complete all scores';end if;
   score:=(a->>i)::numeric;
   if score<>trunc(score) or score<0 or score>(s.content->'questions'->i->>'marks')::numeric then raise exception 'Score outside the allowed range';end if;
  end loop;
  d:=r.data||jsonb_build_object('scores',a,'feedback',p_data->>'feedback');
  if p_data->>'action'<>'save' then
   if length(trim(p_data->>'feedback'))=0 then raise exception 'Add feedback before returning';end if;
   select jsonb_agg((value#>>'{}')::numeric) into a from jsonb_array_elements(a);
   v:=jsonb_build_object('scores',a,'feedback',p_data->>'feedback','returnedAt',now(),'markedBy',jsonb_build_object('email',m.email,'name',m.name,'role',m.role));
   d:=(d-'learnerResponse')||jsonb_build_object('published',v,'feedbackHistory',coalesce(d->'feedbackHistory','[]')||jsonb_build_array(v),'status',case when p_data->>'action'='revise' then 'revision_requested' else 'returned' end);
  end if;
  update public.fc_responses set data=d,revision=revision+1 where session_id=p_session and email=e;
 elsif p_action='reopen' then
  -- Reopen returned marking, e.g. to answer a contested score. Only the marker or the admin may do this.
  e:=p_data->>'email';select * into r from public.fc_responses where session_id=p_session and email=e for update;
  if not found or r.data->>'status'<>'returned' then raise exception 'Only returned feedback can be reopened';end if;
  if r.revision<>p_revision then raise exception 'Response changed. Reload before marking.';end if;
  marker:=r.data->'published'->'markedBy'->>'email';
  if m.role<>'admin' and marker is distinct from m.email then raise exception 'Only the teacher who marked this work, or the admin, can reopen it.' using errcode='42501';end if;
  update public.fc_responses set data=r.data||jsonb_build_object('status','submitted'),revision=revision+1 where session_id=p_session and email=e;
 elsif p_action='attendance' then
  day:=(p_data->>'date')::date;a:=p_data->'rows';
  if day is null or jsonb_typeof(a) is distinct from 'object' then raise exception 'Invalid attendance';end if;
  for e,v in select * from jsonb_each(a) loop
   if not exists(select 1 from public.fc_members where email=e and role='learner') or v->>'status' is null or v->>'status' not in ('unmarked','present','late','absent','excused') or length(coalesce(v->>'note',''))>250 then raise exception 'Invalid attendance row';end if;
  end loop;
  select revision into oldrev from public.fc_attendance where session_id=p_session and meeting=day;
  if coalesce(oldrev,0)<>p_revision then raise exception 'Register changed. Reload before saving.';end if;
  insert into public.fc_attendance values(p_session,day,a,1) on conflict(session_id,meeting) do update set data=excluded.data,revision=fc_attendance.revision+1;
 elsif p_action='review' then
  day:=(p_data->>'date')::date;d:=p_data->'review';
  if day is null or jsonb_typeof(d) is distinct from 'object' or nullif(d->>'start','') is null or nullif(d->>'end','') is null or (d->>'end')::time<=(d->>'start')::time or length(trim(coalesce(d->>'evidence','')))=0 or length(trim(coalesce(d->>'change','')))=0 then raise exception 'Complete the review and check meeting times';end if;
  select revision into oldrev from public.fc_reviews where session_id=p_session and meeting=day;
  if coalesce(oldrev,0)<>p_revision then raise exception 'Review changed. Reload before saving.';end if;
  insert into public.fc_reviews values(p_session,day,d||jsonb_build_object('savedAt',now(),'by',m.name),1) on conflict(session_id,meeting) do update set data=excluded.data,revision=fc_reviews.revision+1;
 else raise exception 'Unknown action';end if;
 return public.fc_session(p_session);
end $$;

-- People -----------------------------------------------------------------------------------------
-- Admins see everything, including drop records and staff. Teachers see learners' names, emails and status only.
create or replace function public.fc_people() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); learners jsonb; staff jsonb;
begin
 if not fc_private.is_staff(m.role) then raise exception 'Teacher or admin access required' using errcode='42501';end if;
 select coalesce(jsonb_agg(case when m.role='admin' then
   jsonb_build_object('email',email,'name',name,'active',active,'addedAt',added_at,'addedBy',added_by,'droppedAt',dropped_at,'droppedBy',dropped_by,'dropReason',drop_reason,'history',history)
  else jsonb_build_object('email',email,'name',name,'active',active,'dropped',dropped_at is not null) end order by name),'[]')
 into learners from public.fc_members where role='learner';
 select coalesce(jsonb_agg(jsonb_build_object('email',email,'name',name,'role',role,'active',active,'addedAt',added_at) order by role,name),'[]')
 into staff from public.fc_members where role in ('admin','teacher') and (m.role='admin' or active);
 return jsonb_build_object('me',jsonb_build_object('email',m.email,'name',m.name,'role',m.role),'learners',learners,'staff',staff);
end $$;

create or replace function public.fc_manage(p_action text,p_data jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); t public.fc_members; e text; nm text; why text;
begin
 if not fc_private.is_staff(m.role) then raise exception 'Teacher or admin access required' using errcode='42501';end if;
 if p_data is null or jsonb_typeof(p_data)<>'object' or length(p_data::text)>5000 then raise exception 'Invalid request';end if;
 e:=lower(trim(p_data->>'email'));nm:=trim(p_data->>'name');
 if e is null or e !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or length(e)>254 then raise exception 'Enter a valid email address';end if;
 select * into t from public.fc_members where email=e;
 if p_action in ('add_learner','add_teacher','rename') and (nullif(nm,'') is null or length(nm)>100) then raise exception 'Enter a name of up to 100 characters';end if;
 if p_action<>'add_learner' and m.role<>'admin' then raise exception 'Only the admin can do this' using errcode='42501';end if;

 if p_action='add_learner' then
  if t.email is not null and t.role<>'learner' then raise exception 'This email belongs to a teacher or admin';end if;
  if t.email is not null and m.role<>'admin' then raise exception 'This learner is already enrolled. Ask the admin to change their details.';end if;
  if t.email is null then
   insert into public.fc_members(email,name,role,active,added_by) values(e,nm,'learner',true,m.email);
   perform fc_private.log(e,'enrolled',m.email);
  else
   update public.fc_members set name=nm where email=e;
   if t.name<>nm then perform fc_private.log(e,'renamed',m.email,jsonb_build_object('from',t.name,'to',nm));end if;
  end if;
 elsif p_action='drop_learner' then
  why:=trim(coalesce(p_data->>'reason',''));
  if t.email is null or t.role<>'learner' then raise exception 'Choose an enrolled learner';end if;
  if t.dropped_at is not null then raise exception 'This learner has already been dropped';end if;
  if length(why)=0 or length(why)>500 then raise exception 'Give a short reason for dropping this learner (up to 500 characters)';end if;
  update public.fc_members set active=false,dropped_at=now(),dropped_by=m.email,drop_reason=why where email=e;
  perform fc_private.log(e,'dropped',m.email,jsonb_build_object('reason',why));
 elsif p_action='reinstate_learner' then
  if t.email is null or t.role<>'learner' then raise exception 'Choose an enrolled learner';end if;
  if t.active and t.dropped_at is null then raise exception 'This learner is already active';end if;
  update public.fc_members set active=true,dropped_at=null,dropped_by=null,drop_reason=null where email=e;
  perform fc_private.log(e,'reinstated',m.email,jsonb_build_object('previousReason',t.drop_reason,'previousDroppedAt',t.dropped_at));
 elsif p_action='add_teacher' then
  if t.email is not null and t.role='learner' then raise exception 'This email is enrolled as a learner. Use a different email for the teacher account.';end if;
  if t.email is not null and t.role='admin' then raise exception 'This email already belongs to an admin';end if;
  if t.email is null then
   insert into public.fc_members(email,name,role,active,added_by) values(e,nm,'teacher',true,m.email);
   perform fc_private.log(e,'teacher_added',m.email);
  else
   update public.fc_members set name=nm,active=true where email=e;
   perform fc_private.log(e,case when t.active then 'renamed' else 'teacher_restored' end,m.email);
  end if;
 elsif p_action='remove_teacher' then
  if t.email is null or t.role<>'teacher' then raise exception 'Choose a teacher';end if;
  if not t.active then raise exception 'This teacher has already been removed';end if;
  update public.fc_members set active=false where email=e;
  perform fc_private.log(e,'teacher_removed',m.email);
 elsif p_action='rename' then
  if t.email is null or t.role not in ('admin','teacher') then raise exception 'Choose a teacher or admin';end if;
  update public.fc_members set name=nm where email=e;
  perform fc_private.log(e,'renamed',m.email,jsonb_build_object('from',t.name,'to',nm));
 else raise exception 'Unknown action';end if;
 return public.fc_people();
end $$;

-- Kept for older pages: adds a learner. Teachers may only add new learners; the admin may also rename
-- or switch access off and on. Dropping should use fc_manage('drop_learner') so a reason is recorded.
create or replace function public.fc_enrol(p_email text,p_name text,p_active boolean default true) returns void language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member();e text:=lower(trim(p_email)); t public.fc_members;
begin
 if not fc_private.is_staff(m.role) then raise exception 'Teacher or admin access required' using errcode='42501';end if;
 if e is null or e !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or length(e)>254 or nullif(trim(p_name),'') is null or length(p_name)>100 or p_active is null then raise exception 'Enter a valid email and name';end if;
 select * into t from public.fc_members where email=e;
 if t.email is not null and t.role<>'learner' then raise exception 'Teacher and admin accounts are managed by the admin';end if;
 if t.email is not null and m.role<>'admin' then raise exception 'This learner is already enrolled. Ask the admin to change their details.';end if;
 if t.email is null and not p_active and m.role<>'admin' then raise exception 'Only the admin can enrol a learner without access';end if;
 if t.email is null then
  insert into public.fc_members(email,name,role,active,added_by) values(e,trim(p_name),'learner',p_active,m.email);
  perform fc_private.log(e,'enrolled',m.email);
 else
  update public.fc_members set name=trim(p_name),active=p_active where email=e;
  perform fc_private.log(e,'updated',m.email,jsonb_build_object('name',trim(p_name),'active',p_active));
 end if;
end $$;

revoke all on all functions in schema fc_private from public,anon,authenticated;
revoke all on function public.fc_people(),public.fc_manage(text,jsonb) from public,anon,authenticated;
grant execute on function public.fc_people(),public.fc_manage(text,jsonb) to authenticated;
commit;
