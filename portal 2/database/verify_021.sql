-- Rollback-only checks for 021 (learner emails). Run after 001-021. Nothing is kept and nothing is sent:
-- the web call is replaced inside this transaction, and the real learners are set inactive inside it.
begin;
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;
create function pg_temp.as_user(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub','21000000-0000-4000-8000-00000000000'||n,true) $$;
create temp table calls(at timestamptz);
create or replace function fc_private.email_call() returns void language sql security definer as $$ insert into pg_temp.calls values(now()) $$;
create or replace function fc_private.email_key_ok(p_key text) returns void language plpgsql as $$ begin if p_key is distinct from 'k' then raise exception 'Not allowed';end if;end $$;
create or replace function fc_private.email_awake(t timestamptz) returns boolean language sql stable as $$ select coalesce(current_setting('t.asleep',true),'')<>'yes' $$;
create function pg_temp.sent(k text,who text) returns bigint language sql as $$ select count(*) from public.fc_emails where kind=k and email=who and status='sent' and not test $$;
-- One run of the timer and the function, with every send succeeding. Returns the messages.
create function pg_temp.go() returns jsonb language plpgsql as $$ declare m jsonb; begin
 perform fc_private.email_tick();m:=public.fc_email_claim('k');
 perform public.fc_email_done('k',(select coalesce(jsonb_agg(jsonb_build_object('ids',x->'ids','ok',true)),'[]') from jsonb_array_elements(m) x));return m; end $$;
update public.fc_members set active=false where role='learner';
update public.fc_sessions set release='{"mode":"closed","selected":[],"openAt":"","dueAt":""}' where id is not null;
delete from public.fc_emails where id>0;
update public.fc_email_settings set on_since=null where id;
insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at)
 select ('21000000-0000-4000-8000-00000000000'||n)::uuid,e,now(),'authenticated','authenticated',now(),now()
 from (values (1,'fc21-admin@example.invalid'),(2,'fc21-t@example.invalid'),(3,'fc21-a@example.invalid')) v(n,e);
insert into public.fc_members(email,name,role,active,added_at) values ('fc21-admin@example.invalid','Test admin','admin',true,now()),('fc21-t@example.invalid','Tee','teacher',true,now()),
 ('fc21-a@example.invalid','Ama','learner',true,now()-interval '9 days'),('fc21-b@example.invalid','Kofi','learner',true,now()-interval '9 days'),('fc21-gone@example.invalid','Gone','learner',false,now());
update public.fc_sessions set release='{"mode":"all","selected":[],"openAt":"","dueAt":""}' where id='01';

-- Access, and the test that must come first.
set local role authenticated;
select pg_temp.as_user(3);
select pg_temp.check(pg_temp.fails('select public.fc_email_status()') and pg_temp.fails($q$select public.fc_email_manage('on')$q$) and pg_temp.fails($q$select public.fc_email_claim('k')$q$) and pg_temp.fails('select * from public.fc_emails'),'a learner reached the emails');
select pg_temp.as_user(2);
select pg_temp.check(pg_temp.fails('select public.fc_email_status()') and pg_temp.fails($q$select public.fc_email_manage('test')$q$),'a teacher reached the emails');
select pg_temp.as_user(1);
select pg_temp.check(pg_temp.fails($q$select public.fc_email_manage('on')$q$),'turned on without a test');
select public.fc_email_manage('test');
select pg_temp.check(pg_temp.fails($q$select public.fc_email_manage('test')$q$),'two tests in a row');
reset role;
do $$ declare m jsonb; begin
 perform pg_temp.check(pg_temp.fails($q$select public.fc_email_claim('wrong')$q$),'wrong key accepted');
 perform set_config('t.asleep','yes',true);
 m:=pg_temp.go();
 perform pg_temp.check(jsonb_array_length(m)=4 and not exists(select 1 from jsonb_array_elements(m) x where x->>'to'<>'fc21-admin@example.invalid' or not (x->>'test')::boolean),'the test went elsewhere, or not at all');
 perform set_config('t.asleep','',true);
 perform pg_temp.check(pg_temp.go()='[]','something was sent while off');
end $$;

-- Turning on: old news is not sent, new things are, once.
set local role authenticated;
select public.fc_email_manage('on');
reset role;
do $$ declare m jsonb; begin
 perform pg_temp.check(pg_temp.go()='[]','learners were emailed about an assignment that was already open');
 update public.fc_sessions set release=jsonb_build_object('mode','scheduled','selected','[]'::jsonb,'openAt',now()-interval '1 minute','dueAt',now()+interval '5 days') where id in ('02','03');
 perform set_config('t.asleep','yes',true);
 perform pg_temp.check(pg_temp.go()='[]','sent at night');
 perform set_config('t.asleep','',true);
 m:=pg_temp.go();
 perform pg_temp.check(jsonb_array_length(m)=2 and jsonb_array_length(m->0->'items')=2 and m->0->>'kind'='opened' and (select count(*) from pg_temp.calls)=3,'opened emails wrong: '||m::text);
 perform pg_temp.check(pg_temp.go()='[]','sent twice');
 -- A deadline moves close: nobody just told about it is reminded, then only those who have not handed it in.
 update public.fc_sessions set release=release||jsonb_build_object('dueAt',now()+interval '20 hours') where id='02';
 perform pg_temp.check(pg_temp.go()='[]','reminded straight after the opening email');
 update public.fc_emails set sent_at=now()-interval '3 days' where kind='opened';
 insert into public.fc_responses values('02','fc21-a@example.invalid','{"status":"submitted","answers":["a","b","c","d"]}',1);
 m:=pg_temp.go();
 perform pg_temp.check(jsonb_array_length(m)=1 and m->0->>'to'='fc21-b@example.invalid' and m->0->>'kind'='due','deadline reminder wrong: '||m::text);
 perform pg_temp.check(pg_temp.go()='[]','reminded twice');
 -- Marks: a saved draft says nothing, returning says it once, without the marks.
 update public.fc_responses set data=data||'{"scores":[1,1,1,1],"feedback":"draft"}' where session_id='02' and email='fc21-a@example.invalid';
 perform pg_temp.check(pg_temp.go()='[]','a marking draft was emailed');
 update public.fc_responses set data=data||jsonb_build_object('status','returned','published',jsonb_build_object('returnedAt',now(),'feedback','SECRET','scores','[1,1,1,1]'::jsonb)) where session_id='02' and email='fc21-a@example.invalid';
 m:=pg_temp.go();
 perform pg_temp.check(jsonb_array_length(m)=1 and m->0->>'kind'='feedback' and position('SECRET' in m::text)=0,'feedback email wrong: '||m::text);
 -- Closed again before sending: dropped.
 update public.fc_sessions set release='{"mode":"all","selected":[],"openAt":"","dueAt":""}' where id='04';
 perform fc_private.email_tick();
 update public.fc_sessions set release=release||'{"mode":"closed"}' where id='04';
 perform pg_temp.check(public.fc_email_claim('k')='[]','emailed about a closed assignment');
 -- A new learner is welcomed. A teacher and an archived learner are not.
 insert into public.fc_members(email,name,role,active,added_at) values('fc21-new@example.invalid','New','learner',true,now()+interval '1 second');
 update public.fc_sessions set release=release||'{"mode":"closed"}' where id is not null;
 m:=pg_temp.go();
 perform pg_temp.check(jsonb_array_length(m)=1 and m->0->>'kind'='welcome' and m->0->>'to'='fc21-new@example.invalid','welcome wrong: '||m::text);
end $$;
-- Failures: a mailbox problem waits, a bad address is given up after three tries.
do $$ declare m jsonb; i int; begin
 update public.fc_sessions set release='{"mode":"selected","selected":["fc21-b@example.invalid"],"openAt":"","dueAt":""}' where id='05';
 perform fc_private.email_tick();m:=public.fc_email_claim('k');
 perform public.fc_email_done('k',jsonb_build_array(jsonb_build_object('ids',m->0->'ids','ok',false,'wait',true,'error','down')));
 perform pg_temp.check((select status='queued' and attempts=0 and error='down' and next_at>now() from public.fc_emails where session_id='05'),'a mailbox failure used up a try');
 for i in 1..3 loop
  update public.fc_emails set next_at=now() where session_id='05';
  m:=public.fc_email_claim('k');
  perform public.fc_email_done('k',jsonb_build_array(jsonb_build_object('ids',m->0->'ids','ok',false,'wait',false,'error','bad')));
 end loop;
 perform pg_temp.check((select status='failed' and attempts=3 from public.fc_emails where session_id='05'),'did not give up');
end $$;
-- The manual welcome, a restore, and turning off.
set local role authenticated;
select pg_temp.as_user(1);
do $$ declare s jsonb; begin
 s:=public.fc_email_status();perform pg_temp.check((s->>'notWelcomed')::int=2,'never signed in count wrong: '||(s->>'notWelcomed'));
 s:=public.fc_email_manage('welcome');perform pg_temp.check((s->>'notWelcomed')::int=0,'welcome not queued');
end $$;
reset role;
do $$ declare b jsonb; begin
 perform pg_temp.check(jsonb_array_length(pg_temp.go())=2,'manual welcome wrong');
 b:=public.fc_backup();
 perform public.fc_manage('delete_learner','{"email":"fc21-a@example.invalid","confirm":"fc21-a@example.invalid"}');
 perform pg_temp.check(not exists(select 1 from public.fc_emails where email='fc21-a@example.invalid'),'a deleted learner stayed in the email log');
 update public.fc_sessions set release='{"mode":"all","selected":[],"openAt":"","dueAt":""}' where id='01';
 perform pg_temp.go();
 perform public.fc_restore(b,true);
 perform pg_temp.check(pg_temp.go()='[]','a restored learner was emailed about old work');
end $$;
set local role authenticated;
select public.fc_email_manage('off');
reset role;
update public.fc_sessions set release='{"mode":"all","selected":[],"openAt":"","dueAt":""}' where id='06';
select pg_temp.check(pg_temp.go()='[]','sent after turning off');
rollback;
select 'verify_021 passed' result;
