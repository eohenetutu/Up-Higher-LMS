begin;
-- Rollback-only checks for 016 (login activity). Run after 001-016. Nothing is kept.
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.as_user(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub','16000000-0000-4000-8000-00000000000'||n,true) $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;
create function pg_temp.entry(e text) returns jsonb language sql as $$ select x from jsonb_array_elements(public.fc_activity()->'learners') x where x->>'email'=e $$;

insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at,last_sign_in_at)
 select ('16000000-0000-4000-8000-00000000000'||n)::uuid,e,now(),'authenticated','authenticated',now(),now(),s
 from (values (1,'fc16-admin@example.invalid',now()),(2,'fc16-t@example.invalid',now()),(3,'fc16-a@example.invalid',now()),(4,'fc16-b@example.invalid',now()-interval '9 days'),(5,'fc16-out@example.invalid',now())) v(n,e,s);
insert into public.fc_members(email,name,role,active) values ('fc16-admin@example.invalid','Test admin','admin',true);
set local role authenticated;
select pg_temp.as_user(1);
do $$ begin
 perform public.fc_manage('add_teacher','{"email":"fc16-t@example.invalid","name":"Teacher"}');
 perform public.fc_manage('add_learner','{"email":"fc16-a@example.invalid","name":"Ama"}');
 perform public.fc_manage('add_learner','{"email":"fc16-b@example.invalid","name":"Ben"}');
 perform pg_temp.check(pg_temp.entry('fc16-a@example.invalid')->'lastSeen'='null' and (pg_temp.entry('fc16-a@example.invalid')->'all'->>'visits')::int=0,'activity before any visit');
end $$;

-- A learner who has just entered a code: one visit, counted as a sign-in. Later calls extend it.
select pg_temp.as_user(3);
do $$ begin perform public.fc_visit_beat(true); perform public.fc_visit_beat(true); end $$;
reset role;
do $$ begin
 perform pg_temp.check((select count(*)=1 and bool_and(signed_in) and sum(active_seconds)=0 from public.fc_visits where email='fc16-a@example.invalid'),'first visit wrong');
 update public.fc_visits set started_at=now()-interval '20 minutes',last_seen_at=clock_timestamp()-interval '60 seconds' where email='fc16-a@example.invalid';
 update auth.users set last_sign_in_at=now()-interval '21 minutes' where email='fc16-a@example.invalid';
end $$;
set local role authenticated;
do $$ begin perform public.fc_visit_beat(false); end $$;
reset role;
do $$ begin
 perform pg_temp.check((select count(*)=1 and sum(active_seconds) between 59 and 62 from public.fc_visits where email='fc16-a@example.invalid'),'a minute of use not counted');
 update public.fc_visits set active_seconds=60,last_seen_at=clock_timestamp()-interval '20 minutes' where email='fc16-a@example.invalid';
end $$;
-- Coming back after a break inside the visit adds nothing; a long gap adds 90 seconds at most.
set local role authenticated;
do $$ begin perform public.fc_visit_beat(true); end $$;
reset role;
do $$ begin
 perform pg_temp.check((select sum(active_seconds)=60 from public.fc_visits where email='fc16-a@example.invalid'),'a break was counted as time on the portal');
 update public.fc_visits set last_seen_at=clock_timestamp()-interval '20 minutes' where email='fc16-a@example.invalid';
end $$;
set local role authenticated;
do $$ begin perform public.fc_visit_beat(false); end $$;
reset role;
do $$ begin
 perform pg_temp.check((select sum(active_seconds)=150 from public.fc_visits where email='fc16-a@example.invalid'),'one call added more than 90 seconds');
 update public.fc_visits set started_at=now()-interval '10 days',last_seen_at=now()-interval '10 days' where email='fc16-a@example.invalid';
 update auth.users set last_sign_in_at=now()-interval '10 days 1 minute' where email='fc16-a@example.invalid';
end $$;
-- After 30 minutes away it is a new visit, without a code because they stayed signed in.
set local role authenticated;
do $$ begin perform public.fc_visit_beat(false); end $$;
reset role;
do $$ begin
 perform pg_temp.check((select count(*)=2 and count(*) filter(where signed_in)=1 and sum(active_seconds)=150 from public.fc_visits where email='fc16-a@example.invalid'),'return visit wrong');
 update auth.users set last_sign_in_at=clock_timestamp() where email='fc16-a@example.invalid';
end $$;
-- Signing out and in again starts another visit straight away.
set local role authenticated;
do $$ begin perform public.fc_visit_beat(true); end $$;
do $$ begin
 perform pg_temp.check(pg_temp.fails('select public.fc_activity()') and pg_temp.fails($q$select public.fc_activity_learner('fc16-a@example.invalid')$q$),'a learner read the log');
 perform pg_temp.check(pg_temp.fails('select * from public.fc_visits') and pg_temp.fails('delete from public.fc_visits'),'the table can be reached directly');
end $$;

-- A learner who was already signed in when the log began has not just signed in.
select pg_temp.as_user(4);
do $$ begin perform public.fc_visit_beat(true); end $$;
-- Teachers are not logged and cannot read the log.
select pg_temp.as_user(2);
do $$ begin
 perform public.fc_visit_beat(true);
 perform pg_temp.check(pg_temp.fails('select public.fc_activity()') and pg_temp.fails($q$select public.fc_activity_learner('fc16-a@example.invalid')$q$),'a teacher read the log');
end $$;
select pg_temp.as_user(5);
do $$ begin perform pg_temp.check(pg_temp.fails('select public.fc_visit_beat(true)') and pg_temp.fails('select public.fc_activity()'),'an unenrolled user got in'); end $$;

select pg_temp.as_user(1);
do $$ declare a jsonb:=pg_temp.entry('fc16-a@example.invalid'); begin
 perform pg_temp.check((a->'all'->>'visits')::int=3 and (a->'all'->>'signIns')::int=2 and (a->'all'->>'seconds')::int=150 and (a->'d7'->>'visits')::int=2 and (a->'d7'->>'seconds')::int=0 and (a->'d30'->>'visits')::int=3,'totals wrong: '||a::text);
 perform pg_temp.check((pg_temp.entry('fc16-b@example.invalid')->'all'->>'signIns')::int=0 and (pg_temp.entry('fc16-b@example.invalid')->'all'->>'visits')::int=1,'an old sign-in was counted again');
 perform pg_temp.check(pg_temp.entry('fc16-t@example.invalid') is null,'a teacher is in the log');
 perform pg_temp.check(jsonb_array_length(public.fc_activity_learner('fc16-a@example.invalid'))=3 and (public.fc_activity_learner('fc16-a@example.invalid')->0->>'signedIn')::boolean,'visit list wrong');
 perform public.fc_manage('drop_learner','{"email":"fc16-a@example.invalid","reason":"Moved"}');
 perform pg_temp.check((pg_temp.entry('fc16-a@example.invalid')->'all'->>'visits')::int=3,'archiving lost the log');
 perform public.fc_manage('delete_learner','{"email":"fc16-a@example.invalid","confirm":"fc16-a@example.invalid"}');
end $$;
reset role;
do $$ begin perform pg_temp.check(not exists(select 1 from public.fc_visits where email in ('fc16-a@example.invalid','fc16-t@example.invalid')),'visits survived a permanent delete, or a teacher was logged'); end $$;
set local role anon;
do $$ begin perform pg_temp.check(pg_temp.fails('select public.fc_visit_beat(true)') and pg_temp.fails('select public.fc_activity()'),'anonymous access'); end $$;
select 'PASS: learner visits, sign-ins and active time are logged; only the admin can read them; archive keeps and delete removes them. Test data rolled back.';
rollback;
