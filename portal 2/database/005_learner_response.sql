-- 005: learners accept or contest returned marks; returned feedback records who marked it.
-- Safe to run once on the existing database. It only replaces two functions; no tables or data change.
-- Stored on each response (fc_responses.data):
--   published.markedBy   {email,name} of the facilitator who returned the feedback
--   learnerResponse      {status:'accepted'|'contested',message,at,returnedAt,markedBy}; cleared when feedback is returned again
--   responseHistory      every accept/contest, kept for the record
begin;
create or replace function public.fc_session(p_session text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); s public.fc_sessions; state jsonb; people jsonb; responses jsonb; att jsonb; rev jsonb; allowed boolean;
begin
 select * into s from public.fc_sessions where id=p_session; if not found then raise exception 'Unknown session';end if;
 allowed:=m.role='facilitator' or fc_private.is_open(s.release,m.email) or exists(select 1 from public.fc_responses where session_id=p_session and email=m.email and data ? 'submittedAt');
 select coalesce(jsonb_agg(jsonb_build_object('id',email,'email',email,'name',name,'active',active) order by name),'[]') into people
 from public.fc_members where (m.role='facilitator' and role='learner') or (m.role='learner' and email=m.email);
 select coalesce(jsonb_object_agg(email,
 (case when m.role='facilitator' then data else jsonb_build_object('status',data->'status','answers',data->'answers','published',data->'published','history',data->'history','submittedAt',data->'submittedAt','late',data->'late','learnerResponse',data->'learnerResponse') end)
 || jsonb_build_object('revision',revision)),'{}') into responses from public.fc_responses where session_id=p_session and (m.role='facilitator' or email=m.email);
 if m.role='facilitator' then
 select coalesce(jsonb_object_agg(meeting::text,jsonb_build_object('rows',data,'revision',revision)),'{}') into att from public.fc_attendance where session_id=p_session;
 select coalesce(jsonb_object_agg(meeting::text,data||jsonb_build_object('revision',revision)),'{}') into rev from public.fc_reviews where session_id=p_session;
 end if;
 state:=jsonb_build_object('release',case when m.role='facilitator' then s.release else jsonb_build_object('mode',case when fc_private.is_open(s.release,m.email) then 'all' else 'closed' end,'selected','[]'::jsonb,'openAt',s.release->>'openAt','dueAt',s.release->>'dueAt') end,
 'revision',s.revision,'people',people,'submissions',responses,'attendance',coalesce(att,'{}'),'reviews',coalesce(rev,'{}'));
 return jsonb_build_object('assignment',case when allowed then s.content else jsonb_build_object('session',s.id,'title',s.content->>'title','questions','[]'::jsonb) end,'state',state);
end $$;
create or replace function public.fc_write(p_session text,p_action text,p_data jsonb,p_revision integer default 0) returns jsonb
language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); s public.fc_sessions; r public.fc_responses; d jsonb; a jsonb; v jsonb; e text; i integer; n integer; score numeric; day date; oldrev integer; nextstatus text;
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
  -- A learner accepts returned marks or contests them. The note is visible to facilitators (and, once roles exist, to the marker and the admin).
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
 elsif m.role<>'facilitator' then raise exception 'Facilitator access required' using errcode='42501';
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
   v:=jsonb_build_object('scores',a,'feedback',p_data->>'feedback','returnedAt',now(),'markedBy',jsonb_build_object('email',m.email,'name',m.name));
   d:=(d-'learnerResponse')||jsonb_build_object('published',v,'feedbackHistory',coalesce(d->'feedbackHistory','[]')||jsonb_build_array(v),'status',case when p_data->>'action'='revise' then 'revision_requested' else 'returned' end);
  end if;
  update public.fc_responses set data=d,revision=revision+1 where session_id=p_session and email=e;
 elsif p_action='reopen' then
  -- Reopen returned marking, e.g. to answer a contested score. The learner keeps seeing the last returned feedback until it is returned again.
  e:=p_data->>'email';select * into r from public.fc_responses where session_id=p_session and email=e for update;
  if not found or r.data->>'status'<>'returned' then raise exception 'Only returned feedback can be reopened';end if;
  if r.revision<>p_revision then raise exception 'Response changed. Reload before marking.';end if;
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
  insert into public.fc_reviews values(p_session,day,d||jsonb_build_object('savedAt',now()),1) on conflict(session_id,meeting) do update set data=excluded.data,revision=fc_reviews.revision+1;
 else raise exception 'Unknown action';end if;
 return public.fc_session(p_session);
end $$;
commit;
