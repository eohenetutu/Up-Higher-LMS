begin;
create schema if not exists fc_private;
revoke all on schema fc_private from public, anon, authenticated;
create table public.fc_members (
 email text primary key check(email=lower(email)), name text not null check(length(name) between 1 and 100),
 role text not null check(role in ('facilitator','learner')), active boolean not null default true
);
create table public.fc_sessions (
 id text primary key check(id ~ '^[0-9]{2}$'), content jsonb not null,
 release jsonb not null default '{"mode":"closed","selected":[],"openAt":"","dueAt":""}', revision integer not null default 0
);
create table public.fc_responses (
 session_id text references public.fc_sessions(id), email text references public.fc_members(email),
 data jsonb not null, revision integer not null default 1, primary key(session_id,email)
);
create table public.fc_attendance (
 session_id text references public.fc_sessions(id), meeting date not null, data jsonb not null,
 revision integer not null default 1, primary key(session_id,meeting)
);
create table public.fc_reviews (
 session_id text references public.fc_sessions(id), meeting date not null, data jsonb not null,
 revision integer not null default 1, primary key(session_id,meeting)
);
alter table public.fc_members enable row level security;
alter table public.fc_sessions enable row level security;
alter table public.fc_responses enable row level security;
alter table public.fc_attendance enable row level security;
alter table public.fc_reviews enable row level security;
revoke all on public.fc_members,public.fc_sessions,public.fc_responses,public.fc_attendance,public.fc_reviews from public,anon,authenticated;
-- Direct table access is denied. The narrowly scoped RPCs below enforce membership,
-- field validation, ownership, release times, revisions and private feedback.
create function fc_private.email() returns text language sql stable security definer set search_path='' as $$
 select lower(email) from auth.users where id=auth.uid() and email_confirmed_at is not null
$$;
create function fc_private.member() returns public.fc_members language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members;
begin
 select * into m from public.fc_members where email=fc_private.email() and active;
 if m.email is null then raise exception 'Please ask the facilitator to enrol your verified email address.' using errcode='42501'; end if;
 return m;
end $$;
create function fc_private.is_open(r jsonb,e text) returns boolean language sql stable set search_path='' as $$
 select coalesce(r->>'mode'='all' or (r->>'mode'='selected' and (r->'selected') ? e)
 or (r->>'mode'='scheduled' and nullif(r->>'openAt','')::timestamptz<=now()),false)
$$;
create function public.fc_catalogue() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); result jsonb;
begin
 select jsonb_agg(jsonb_build_object('session',s.id,'title',s.content->>'title','open',fc_private.is_open(s.release,m.email),
 'status',r.data->>'status','dueAt',s.release->>'dueAt') order by s.id) into result
 from public.fc_sessions s left join public.fc_responses r on r.session_id=s.id and r.email=m.email;
 return jsonb_build_object('user',jsonb_build_object('id',m.email,'name',m.name,'role',m.role),'sessions',coalesce(result,'[]'));
end $$;
create function public.fc_session(p_session text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); s public.fc_sessions; state jsonb; people jsonb; responses jsonb; att jsonb; rev jsonb; allowed boolean;
begin
 select * into s from public.fc_sessions where id=p_session; if not found then raise exception 'Unknown session';end if;
 allowed:=m.role='facilitator' or fc_private.is_open(s.release,m.email) or exists(select 1 from public.fc_responses where session_id=p_session and email=m.email and data ? 'submittedAt');
 select coalesce(jsonb_agg(jsonb_build_object('id',email,'email',email,'name',name,'active',active) order by name),'[]') into people
 from public.fc_members where (m.role='facilitator' and role='learner') or email=m.email;
 select coalesce(jsonb_object_agg(email,
 (case when m.role='facilitator' then data else jsonb_build_object('status',data->'status','answers',data->'answers','published',data->'published','history',data->'history','submittedAt',data->'submittedAt','late',data->'late') end)
 || jsonb_build_object('revision',revision)),'{}') into responses from public.fc_responses where session_id=p_session and (m.role='facilitator' or email=m.email);
 if m.role='facilitator' then
 select coalesce(jsonb_object_agg(meeting::text,jsonb_build_object('rows',data,'revision',revision)),'{}') into att from public.fc_attendance where session_id=p_session;
 select coalesce(jsonb_object_agg(meeting::text,data||jsonb_build_object('revision',revision)),'{}') into rev from public.fc_reviews where session_id=p_session;
 end if;
 state:=jsonb_build_object('release',case when m.role='facilitator' then s.release else jsonb_build_object('mode',case when fc_private.is_open(s.release,m.email) then 'all' else 'closed' end,'selected','[]'::jsonb,'openAt',s.release->>'openAt','dueAt',s.release->>'dueAt') end,
 'revision',s.revision,'people',people,'submissions',responses,'attendance',coalesce(att,'{}'),'reviews',coalesce(rev,'{}'));
 return jsonb_build_object('assignment',case when allowed then s.content else jsonb_build_object('session',s.id,'title',s.content->>'title','questions','[]'::jsonb) end,'state',state);
end $$;
create function public.fc_write(p_session text,p_action text,p_data jsonb,p_revision integer default 0) returns jsonb
language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); s public.fc_sessions; r public.fc_responses; d jsonb; a jsonb; v jsonb; e text; i integer; n integer; score numeric; day date; oldrev integer; nextstatus text;
begin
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
   v:=jsonb_build_object('scores',a,'feedback',p_data->>'feedback','returnedAt',now());
   d:=d||jsonb_build_object('published',v,'feedbackHistory',coalesce(d->'feedbackHistory','[]')||jsonb_build_array(v),'status',case when p_data->>'action'='revise' then 'revision_requested' else 'returned' end);
  end if;
  update public.fc_responses set data=d,revision=revision+1 where session_id=p_session and email=e;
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
create function public.fc_enrol(p_email text,p_name text,p_active boolean default true) returns void language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member();e text:=lower(trim(p_email));
begin
 if m.role<>'facilitator' then raise exception 'Facilitator access required' using errcode='42501';end if;
 if e is null or e !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or length(e)>254 or nullif(trim(p_name),'') is null or length(p_name)>100 or p_active is null then raise exception 'Enter a valid email and name';end if;
 if exists(select 1 from public.fc_members where email=e and role='facilitator') then raise exception 'Facilitator roles are managed by the project owner';end if;
 insert into public.fc_members values(e,trim(p_name),'learner',p_active) on conflict(email) do update set name=excluded.name,active=excluded.active;
end $$;
revoke all on all functions in schema fc_private from public,anon,authenticated;
revoke all on function public.fc_catalogue(),public.fc_session(text),public.fc_write(text,text,jsonb,integer),public.fc_enrol(text,text,boolean) from public,anon,authenticated;
grant execute on function public.fc_catalogue(),public.fc_session(text),public.fc_write(text,text,jsonb,integer),public.fc_enrol(text,text,boolean) to authenticated;
insert into public.fc_members values('eohenetutu7@gmail.com','Course facilitator','facilitator',true);
commit;
