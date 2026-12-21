-- Rollback-only checks for 018 (next class). Run after 001-018. Nothing is kept.
begin;
create function pg_temp.fails(sql text) returns boolean language plpgsql as $$
begin execute sql; return false; exception when others then return true; end $$;
create function pg_temp.check(ok boolean,what text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FAIL: %',what; end if; end $$;
create function pg_temp.as_user(n int) returns void language sql as $$ select set_config('request.jwt.claim.sub','18000000-0000-4000-8000-00000000000'||n,true) $$;
insert into auth.users(id,email,email_confirmed_at,role,aud,created_at,updated_at)
 select ('18000000-0000-4000-8000-00000000000'||n)::uuid,e,now(),'authenticated','authenticated',now(),now()
 from (values (1,'fc18-admin@example.invalid'),(2,'fc18-t@example.invalid'),(3,'fc18-a@example.invalid'),(4,'fc18-out@example.invalid')) v(n,e);
insert into public.fc_members(email,name,role,active) values ('fc18-admin@example.invalid','Test admin','admin',true),('fc18-t@example.invalid','Tee','teacher',true),('fc18-a@example.invalid','Ama','learner',true);
delete from public.fc_class where id;
-- The date arithmetic, at fixed times. 2 January 2027 is a Saturday (day 6).
do $$ declare c public.fc_class; begin
 c.usual_day:=6;c.usual_time:='16:00';c.next_mode:='usual';
 perform pg_temp.check(fc_private.next_class(c,'2026-12-30 10:00Z')='2027-01-02 16:00Z','next Saturday wrong');
 perform pg_temp.check(fc_private.next_class(c,'2027-01-02 17:29Z')='2027-01-02 16:00Z','class in progress disappeared');
 perform pg_temp.check(fc_private.next_class(c,'2027-01-02 17:30Z')='2027-01-09 16:00Z','did not move to the next week');
 c.next_mode:='moved';c.moved_at:='2026-12-31 18:00Z';c.replaces:='2027-01-02 16:00Z';
 perform pg_temp.check(fc_private.next_class(c,'2026-12-30 10:00Z')='2026-12-31 18:00Z','moved class wrong');
 perform pg_temp.check(fc_private.next_class(c,'2027-01-01 10:00Z')='2027-01-09 16:00Z','the class that was moved showed again');
 c.moved_at:='2027-01-05 18:00Z';
 perform pg_temp.check(fc_private.next_class(c,'2027-01-03 10:00Z')='2027-01-05 18:00Z' and fc_private.next_class(c,'2027-01-05 20:00Z')='2027-01-09 16:00Z','class moved later wrong');
 c.usual_time:='23:30';c.next_mode:='usual';
 perform pg_temp.check(fc_private.next_class(c,'2027-01-03 00:30Z')='2027-01-02 23:30Z','class across midnight wrong');
end $$;
set local role authenticated;
select pg_temp.as_user(1);
do $$ declare j jsonb; begin
 perform pg_temp.check(public.fc_next_class()->>'mode'='unset','should start unset');
 j:=public.fc_set_class('{"usualDay":"6","usualTime":"16:00","link":"https://meet.google.com/abc-defg-hij","mode":"usual"}');
 perform pg_temp.check(j->>'mode'='usual' and (j->>'at')::timestamptz>now()-interval '90 minutes' and j->>'usualTime'='16:00','usual class wrong');
 j:=public.fc_set_class('{"usualDay":"6","usualTime":"16:00","link":"https://meet.google.com/abc-defg-hij","mode":"tbc","note":"Watch this space"}');
 perform pg_temp.check(j->>'mode'='tbc' and j->'at'='null' and j->>'note'='Watch this space' and j->>'link' is not null,'to be confirmed wrong');
 j:=public.fc_set_class(jsonb_build_object('usualDay','6','usualTime','16:00','mode','moved','movedAt',now()+interval '1 day'));
 perform pg_temp.check(j->>'mode'='moved' and (j->>'at')::timestamptz=now()+interval '1 day','moved wrong');
 perform pg_temp.check(pg_temp.fails($q$select public.fc_set_class('{"mode":"usual"}')$q$) and pg_temp.fails($q$select public.fc_set_class('{"mode":"moved"}')$q$) and pg_temp.fails($q$select public.fc_set_class('{"mode":"moved","movedAt":"2020-01-01T00:00Z"}')$q$)
  and pg_temp.fails($q$select public.fc_set_class('{"mode":"tbc","link":"javascript:alert(1)"}')$q$) and pg_temp.fails($q$select public.fc_set_class('{"mode":"tbc","usualDay":"6"}')$q$) and pg_temp.fails($q$select public.fc_set_class('{"mode":"usual","usualDay":"9","usualTime":"16:00"}')$q$) and pg_temp.fails($q$select public.fc_set_class('{}')$q$) and pg_temp.fails('select public.fc_set_class(null)'),'bad input accepted');
 perform pg_temp.check(pg_temp.fails('select * from public.fc_class'),'the table can be reached directly');
end $$;
select pg_temp.as_user(2);
do $$ begin perform pg_temp.check(public.fc_next_class()->>'mode'='moved' and pg_temp.fails($q$select public.fc_set_class('{"mode":"tbc"}')$q$),'teacher access wrong'); end $$;
select pg_temp.as_user(3);
do $$ begin perform pg_temp.check(public.fc_next_class()->>'mode'='moved' and pg_temp.fails($q$select public.fc_set_class('{"mode":"tbc"}')$q$),'learner access wrong'); end $$;
select pg_temp.as_user(4);
do $$ begin perform pg_temp.check(pg_temp.fails('select public.fc_next_class()'),'someone not enrolled read the class link'); end $$;
rollback;
select 'verify_018 passed' result;
