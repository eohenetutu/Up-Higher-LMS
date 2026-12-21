-- Rollback-only checks for 020 (marking guides). Run after 001-020. Nothing is kept.
begin;
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;
create function pg_temp.as_user(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub','20000000-0000-4000-8000-00000000000'||n,true) $$;
insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at)
 select ('20000000-0000-4000-8000-00000000000'||n)::uuid,e,now(),'authenticated','authenticated',now(),now()
 from (values (1,'fc20-admin@example.invalid'),(2,'fc20-t@example.invalid'),(3,'fc20-a@example.invalid'),(4,'fc20-stranger@example.invalid')) v(n,e);
insert into public.fc_members(email,name,role,active) values ('fc20-admin@example.invalid','Test admin','admin',true),('fc20-t@example.invalid','Teacher Tee','teacher',true),('fc20-a@example.invalid','Ama','learner',true);
update public.fc_sessions set release='{"mode":"all","selected":[],"openAt":"","dueAt":""}' where id='03';
insert into public.fc_marking_guides(session_id,guide) values('03','{"questions":[{"criteria":["SECRET-GUIDE"]}]}') on conflict(session_id) do update set guide=excluded.guide;
create table pg_temp.keep(v jsonb);grant all on pg_temp.keep to authenticated;
create function pg_temp.lose() returns void language sql security definer as $$ delete from public.fc_marking_guides where session_id='03' $$;
set local role authenticated;
select pg_temp.as_user(3);
do $$ begin
 perform pg_temp.check(pg_temp.fails($q$select public.fc_marking_guide('03')$q$),'a learner read a marking guide');
 perform public.fc_write('03','submit','{"answers":["one","two","three","four"]}',0);
 perform pg_temp.check(position('SECRET-GUIDE' in public.fc_session('03')::text||public.fc_catalogue()::text||public.fc_content()::text)=0,'a marking guide leaked into a learner page');
end $$;
select pg_temp.as_user(4);
select pg_temp.check(pg_temp.fails($q$select public.fc_marking_guide('03')$q$),'someone who is not enrolled read a marking guide');
select pg_temp.as_user(2);
do $$ begin
 perform pg_temp.check(public.fc_marking_guide('03')->'questions'->0->'criteria'->>0='SECRET-GUIDE','a teacher cannot read the marking guide');
 perform pg_temp.check(pg_temp.fails('select * from public.fc_marking_guides') and pg_temp.fails('select public.fc_backup()'),'a table or the backup is exposed');
end $$;
select pg_temp.as_user(1);
do $$ declare b jsonb; c jsonb; begin
 perform pg_temp.check(public.fc_marking_guide('03') is not null,'the admin cannot read the marking guide');
 b:=public.fc_backup();
 perform pg_temp.check(position('SECRET-GUIDE' in b::text)>0,'guides are missing from the backup');
 perform pg_temp.lose();
 perform pg_temp.check(public.fc_marking_guide('03') is null,'test guide not removed');
 c:=public.fc_restore(b,false);
 perform pg_temp.check((c->>'markingGuides')::int=1 and public.fc_marking_guide('03') is null,'counting wrong, or it changed records');
 perform public.fc_restore(b #- '{tables,markingGuides}',true);
 perform pg_temp.check(public.fc_marking_guide('03') is null,'an older backup should restore without guides');
 perform public.fc_restore(b,true);
 perform pg_temp.check(public.fc_marking_guide('03')->'questions'->0->'criteria'->>0='SECRET-GUIDE','the guide did not come back');
end $$;
reset role;
rollback;
select 'verify_020 passed' result;
