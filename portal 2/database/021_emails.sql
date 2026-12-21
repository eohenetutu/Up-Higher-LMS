-- 021: emails to learners (owner's suggestions list, item 3).
-- Run once, after 020. It adds to the database and changes no learner, submission, mark, register or review.
-- Running it sends nothing: emails start switched off, and only the admin can turn them on.
--
-- Four emails, to active learners only:
--   welcome   when the admin adds a learner: what the portal is and how to sign in
--   opened    when an assignment opens for them and they have not handed it in
--   due       in the last 24 hours before a deadline, if they have not handed it in
--   feedback  when marked work comes back, or a revision is asked for. It never contains the marks.
--
-- Every five minutes fc_private.email_tick() looks for emails that are due. If there are any it calls the Edge Function
-- class-emails (functions/class-emails/index.ts), which takes them with fc_email_claim, sends them through the class Gmail
-- and reports back with fc_email_done. The Gmail address and app password are secrets of that function, never stored here.
-- Nothing goes out between 9 pm and 7 am Ghana time; it waits for the morning. Everything is checked again just before
-- sending, so an assignment closed or handed in meanwhile is not emailed about.
-- Each email is one line in fc_emails, and the unique key stops the same thing being sent twice.
--
-- Not in the backup, on purpose: after a restore, emails are off and turning them on starts afresh.
begin;

create table if not exists public.fc_email_settings (
 id boolean primary key default true check(id), on_since timestamptz, changed_at timestamptz, changed_by text
);
insert into public.fc_email_settings(id) values(true) on conflict do nothing;
create table if not exists public.fc_emails (
 id bigint generated always as identity primary key,
 kind text not null check(kind in ('welcome','opened','due','feedback')),
 email text not null references public.fc_members(email) on update cascade on delete cascade,
 session_id text references public.fc_sessions(id), ref text not null, test boolean not null default false,
 status text not null default 'queued' check(status in ('queued','sending','sent','failed','skipped')),
 attempts integer not null default 0, created_at timestamptz not null default now(), next_at timestamptz not null default now(),
 sent_at timestamptz, error text, unique(kind,email,ref)
);
create index if not exists fc_emails_waiting on public.fc_emails(next_at) where status in ('queued','sending');
alter table public.fc_email_settings enable row level security;
alter table public.fc_emails enable row level security;
revoke all on public.fc_email_settings,public.fc_emails from public,anon,authenticated;

create or replace function fc_private.email_awake(t timestamptz) returns boolean language sql stable set search_path='' as $$
 select extract(hour from t at time zone 'Africa/Accra') between 7 and 20
$$;

-- Every email that ought to have gone to someone as things stand now, whether or not it already has.
create or replace function fc_private.emails_due() returns table(kind text,email text,session_id text,ref text) language sql stable security definer set search_path='' as $$
 with l as (select m.email,m.added_at from public.fc_members m where m.role='learner' and m.active),
 w as (select l.email,s.id,nullif(s.release->>'dueAt','')::timestamptz due,fc_private.is_open(s.release,l.email) open,r.data
  from l cross join public.fc_sessions s left join public.fc_responses r on r.session_id=s.id and r.email=l.email)
 select 'welcome',l.email,null,'welcome' from l join public.fc_email_settings c on l.added_at>=c.on_since
 union all select 'opened',w.email,w.id,w.id from w where w.open and (w.due is null or w.due>now()) and coalesce(w.data->>'status','draft')='draft'
 -- A learner told in the last 12 hours that it opened has just seen the deadline.
 union all select 'due',w.email,w.id,w.id||' '||extract(epoch from w.due)::bigint from w
  where w.open and w.due>now() and w.due<=now()+interval '24 hours' and coalesce(w.data->>'status','draft') in ('draft','revision_requested')
   and not exists(select 1 from public.fc_emails e where e.kind='opened' and e.email=w.email and e.session_id=w.id and not e.test
    and (e.status in ('queued','sending') or e.sent_at>now()-interval '12 hours'))
 union all select 'feedback',w.email,w.id,w.id||' '||(w.data->'published'->>'returnedAt') from w
  where w.data->>'status' in ('returned','revision_requested') and w.data->'published'->>'returnedAt' is not null and w.data->'learnerResponse'->>'status' is null
$$;
create or replace function fc_private.email_queue() returns void language sql security definer set search_path='' as $$
 insert into public.fc_emails(kind,email,session_id,ref) select d.kind,d.email,d.session_id,d.ref from fc_private.emails_due() d where d.kind<>'due' on conflict do nothing;
$$;
create or replace function fc_private.email_queue_due() returns void language sql security definer set search_path='' as $$
 insert into public.fc_emails(kind,email,session_id,ref) select d.kind,d.email,d.session_id,d.ref from fc_private.emails_due() d where d.kind='due' on conflict do nothing;
$$;

-- Lines that may be sent this minute.
create or replace function fc_private.email_ready() returns setof public.fc_emails language sql stable security definer set search_path='' as $$
 with d as materialized (select * from fc_private.emails_due())
 select e.* from public.fc_emails e join public.fc_members m on m.email=e.email and m.active cross join public.fc_email_settings c
 where e.status='queued' and e.next_at<=now() and (e.test or (c.on_since is not null and fc_private.email_awake(now())
  and (e.kind='welcome' or exists(select 1 from d where d.kind=e.kind and d.email=e.email and d.ref=e.ref))))
$$;

create or replace function fc_private.email_refresh() returns void language plpgsql security definer set search_path='' as $$
begin
 -- A send that never reported back is tried again. Anything still waiting after two days is out of date.
 update public.fc_emails set status='queued' where status='sending' and next_at<now()-interval '15 minutes';
 update public.fc_emails set status='skipped',error=coalesce(error,'No longer needed') where status='queued' and created_at<now()-interval '2 days';
 if exists(select 1 from public.fc_email_settings where on_since is not null) and fc_private.email_awake(now()) then
  perform fc_private.email_queue();
  perform fc_private.email_queue_due();
 end if;
end $$;

-- Wakes the Edge Function. The key is made below, lives in Supabase Vault and only shows that the call came from here.
create or replace function fc_private.email_call() returns void language plpgsql security definer set search_path='' as $$
begin
 perform net.http_post(url:='https://aokqmzyoowrweqfeovnc.supabase.co/functions/v1/class-emails',body:='{}'::jsonb,
  headers:=jsonb_build_object('Content-Type','application/json','x-email-key',(select decrypted_secret from vault.decrypted_secrets where name='class_email_key')),timeout_milliseconds:=120000);
end $$;
create or replace function fc_private.email_tick() returns void language plpgsql security definer set search_path='' as $$
begin
 perform fc_private.email_refresh();
 if exists(select 1 from fc_private.email_ready()) then perform fc_private.email_call();end if;
end $$;

-- For the Edge Function only ---------------------------------------------------------------------
create or replace function fc_private.email_key_ok(p_key text) returns void language plpgsql stable security definer set search_path='' as $$
begin
 if p_key is null or not exists(select 1 from vault.decrypted_secrets where name='class_email_key' and decrypted_secret=p_key) then raise exception 'Not allowed' using errcode='42501';end if;
end $$;
-- Takes up to 40 messages. Several assignments of one kind for one learner make one message.
-- A free Gmail account may send to 500 addresses a day; this stops at 400.
create or replace function public.fc_email_claim(p_key text) returns jsonb language plpgsql security definer set search_path='' as $$
declare room integer; picked bigint[]; result jsonb;
begin
 perform fc_private.email_key_ok(p_key);
 perform 1 from public.fc_email_settings where id for update;
 perform fc_private.email_refresh();
 select 400-count(*) into room from (select distinct email,kind,sent_at from public.fc_emails where sent_at>now()-interval '24 hours') x;
 with r as (select * from fc_private.email_ready()),
  g as (select email,kind,test from r group by 1,2,3 order by test desc,min(created_at),email,kind limit greatest(0,least(40,room)))
 select coalesce(array_agg(r.id),'{}') into picked from r join g using(email,kind,test);
 update public.fc_emails set status='sending',attempts=attempts+1,next_at=now() where id=any(picked);
 select coalesce(jsonb_agg(x.msg),'[]') into result from (
  select jsonb_build_object('ids',jsonb_agg(e.id),'kind',e.kind,'test',e.test,'to',e.email,'name',m.name,'items',
   coalesce(jsonb_agg(jsonb_build_object('session',s.id,'title',s.content->>'title','dueAt',nullif(s.release->>'dueAt',''),'revise',coalesce(r.data->>'status'='revision_requested',false)) order by s.id) filter(where s.id is not null),'[]')) msg
  from public.fc_emails e join public.fc_members m on m.email=e.email left join public.fc_sessions s on s.id=e.session_id
   left join public.fc_responses r on r.session_id=e.session_id and r.email=e.email
  where e.id=any(picked) group by e.kind,e.test,e.email,m.name) x;
 return result;
end $$;
-- results: [{ids, ok, error, wait}]. wait: the whole mailbox failed (such as a wrong password), so it is not that email's fault.
create or replace function public.fc_email_done(p_key text,p_results jsonb) returns void language plpgsql security definer set search_path='' as $$
declare x jsonb; ids bigint[];
begin
 perform fc_private.email_key_ok(p_key);
 for x in select value from jsonb_array_elements(p_results) loop
  select array_agg(value::bigint) into ids from jsonb_array_elements_text(x->'ids');
  if (x->>'ok')::boolean then
   update public.fc_emails set status='sent',sent_at=now(),error=null where id=any(ids) and status='sending';
  else
   update public.fc_emails set error=left(x->>'error',300),attempts=attempts-case when (x->>'wait')::boolean then 1 else 0 end,
    status=case when test or (attempts>=3 and not coalesce((x->>'wait')::boolean,false)) then 'failed' else 'queued' end,next_at=now()+interval '20 minutes'
    where id=any(ids) and status='sending';
  end if;
 end loop;
end $$;

-- For the admin ----------------------------------------------------------------------------------
create or replace function fc_private.never_signed_in() returns setof text language sql stable security definer set search_path='' as $$
 select m.email from public.fc_members m where m.role='learner' and m.active
  and not exists(select 1 from auth.users u where lower(u.email)=m.email and u.last_sign_in_at is not null)
  and not exists(select 1 from public.fc_emails e where e.email=m.email and e.kind='welcome' and e.status in ('queued','sending','sent') and not e.test)
$$;
create or replace function public.fc_email_status() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); c public.fc_email_settings;
begin
 if m.role<>'admin' then raise exception 'Only the admin can see the reminder emails' using errcode='42501';end if;
 select * into c from public.fc_email_settings;
 return jsonb_build_object('on',c.on_since is not null,'onSince',c.on_since,'tested',exists(select 1 from public.fc_emails where test and status='sent'),
  'awake',fc_private.email_awake(now()),'learners',(select count(*) from public.fc_members where role='learner' and active),
  'notWelcomed',(select count(*) from fc_private.never_signed_in()),
  'dueNow',(select count(distinct d.email) from fc_private.emails_due() d where d.kind='due' and not exists(select 1 from public.fc_emails e where e.kind=d.kind and e.email=d.email and e.ref=d.ref)),
  'log',(select coalesce(jsonb_agg(to_jsonb(x) order by x.at desc,x.id desc),'[]') from (
   select e.id,e.kind,e.test,e.status,e.error,e.session_id "session",p.name,e.email,coalesce(e.sent_at,e.created_at) at
   from public.fc_emails e join public.fc_members p on p.email=e.email where e.status<>'skipped' order by coalesce(e.sent_at,e.created_at) desc,e.id desc limit 100) x));
end $$;
create or replace function public.fc_email_manage(p_action text) returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); c public.fc_email_settings; k text;
begin
 if m.role<>'admin' then raise exception 'Only the admin can manage the reminder emails' using errcode='42501';end if;
 select * into c from public.fc_email_settings where id for update;
 if p_action='test' then
  if exists(select 1 from public.fc_emails where test and email=m.email and created_at>now()-interval '1 minute') then raise exception 'A test was just sent. Wait a minute before sending another.';end if;
  foreach k in array array['welcome','opened','due','feedback'] loop
   insert into public.fc_emails(kind,email,session_id,ref,test) values(k,m.email,case when k<>'welcome' then '00' end,'test '||now(),true);
  end loop;
  perform fc_private.email_call();
 elsif p_action='on' then
  if c.on_since is not null then return public.fc_email_status();end if;
  if not exists(select 1 from public.fc_emails where test and status='sent') then raise exception 'Send yourself a test first, and check that it arrives';end if;
  -- What has already opened or been returned is old news, so it is noted as skipped. Coming deadlines still count.
  update public.fc_emails set status='skipped' where status='queued' and not test;
  perform fc_private.email_queue();
  update public.fc_emails set status='skipped' where status='queued' and not test;
  update public.fc_email_settings set on_since=now(),changed_at=now(),changed_by=m.email where id;
 elsif p_action='off' then
  update public.fc_email_settings set on_since=null,changed_at=now(),changed_by=m.email where id;
 elsif p_action='welcome' then
  if c.on_since is null then raise exception 'Turn the emails on first';end if;
  insert into public.fc_emails(kind,email,ref) select 'welcome',e,'welcome' from fc_private.never_signed_in() e
   on conflict(kind,email,ref) do update set status='queued',attempts=0,created_at=now(),next_at=now(),error=null;
  if fc_private.email_awake(now()) then perform fc_private.email_call();end if;
 else raise exception 'Unknown action';end if;
 return public.fc_email_status();
end $$;

-- Putting records back from a backup must not email learners about old work.
do $$ begin
 if to_regprocedure('fc_private.put_back_020(jsonb)') is null then alter function fc_private.put_back(jsonb) rename to put_back_020;end if;
end $$;
create or replace function fc_private.put_back(t jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare c jsonb; before text[];
begin
 select coalesce(array_agg(kind||'|'||email||'|'||ref),'{}') into before from fc_private.emails_due();
 c:=fc_private.put_back_020(t);
 insert into public.fc_emails(kind,email,session_id,ref,status) select d.kind,d.email,d.session_id,d.ref,'skipped' from fc_private.emails_due() d
  where d.kind<>'due' and d.kind||'|'||d.email||'|'||d.ref<>all(before) on conflict do nothing;
 return c;
end $$;

revoke all on all functions in schema fc_private from public,anon,authenticated;
revoke all on function public.fc_email_claim(text),public.fc_email_done(text,jsonb),public.fc_email_status(),public.fc_email_manage(text) from public,anon,authenticated;
grant execute on function public.fc_email_claim(text),public.fc_email_done(text,jsonb) to service_role;
grant execute on function public.fc_email_status(),public.fc_email_manage(text) to authenticated;

-- The timer, the web call and the key. Skipped on a plain Postgres used for testing.
do $$ begin
 if exists(select 1 from pg_available_extensions where name='pg_cron') then
  create extension if not exists pg_cron;
  create extension if not exists pg_net;
  if not exists(select 1 from vault.secrets where name='class_email_key') then
   perform vault.create_secret(replace(gen_random_uuid()::text||gen_random_uuid()::text,'-',''),'class_email_key','Lets the database call the class-emails function');
  end if;
  perform cron.schedule('class-emails','*/5 * * * *','select fc_private.email_tick()');
 end if;
end $$;
commit;
