-- 012: marking audit trail for the admin (owner's update list, item 9: audit trail, marking part).
-- Run once, after 011. It changes no marks, answers, contests or existing functions.
--
-- What it adds:
--   * Table fc_marking_log: one line for each step on a learner's piece of work, with the time and the person.
--     Steps: started, submitted, marking_saved, returned, revision_requested, accepted, contested, reopened.
--   * A trigger on fc_responses that writes the line in the same transaction as the change itself, so a step
--     cannot be saved without being logged, whichever function made the change.
--   * fc_marking_trail(session, learner): the admin reads the trail. Teachers and learners cannot.
--   * Earlier work is filled in from the history already kept on each response. Marking drafts and the time at which
--     a teacher reopened marking were never stored before now, so those steps only appear from here on.
-- The log is append-only: signed-in users have no direct access to it, and updates and deletes are refused.
begin;

create table if not exists public.fc_marking_log (
 id bigint generated always as identity primary key,
 session_id text not null references public.fc_sessions(id), learner text not null references public.fc_members(email),
 at timestamptz not null default now(), event text not null check(event in ('started','submitted','marking_saved','returned','revision_requested','accepted','contested','reopened')),
 actor text, actor_name text, actor_role text, detail jsonb not null default '{}'::jsonb
);
create index if not exists fc_marking_log_work on public.fc_marking_log(session_id,learner,at,id);
alter table public.fc_marking_log enable row level security;
revoke all on public.fc_marking_log from public,anon,authenticated;

create or replace function fc_private.marking_log_locked() returns trigger language plpgsql set search_path='' as $$
begin raise exception 'The marking log cannot be changed'; end $$;
drop trigger if exists fc_marking_log_locked on public.fc_marking_log;
create trigger fc_marking_log_locked before update or delete on public.fc_marking_log for each row execute function fc_private.marking_log_locked();

-- Works out which steps a change to a response represents. One change is normally one step.
create or replace function fc_private.log_marking() returns trigger language plpgsql security definer set search_path='' as $$
declare o jsonb:=case when tg_op='UPDATE' then old.data else '{}'::jsonb end; d jsonb:=new.data; who public.fc_members;
 contested boolean:=coalesce(o->'learnerResponse'->>'status'='contested',false);
 subs integer:=jsonb_array_length(coalesce(d->'history','[]')); osubs integer:=jsonb_array_length(coalesce(o->'history','[]'));
begin
 select * into who from public.fc_members where email=fc_private.email();
 if subs>osubs then
  insert into public.fc_marking_log(session_id,learner,event,actor,actor_name,actor_role,detail) values(new.session_id,new.email,'submitted',who.email,who.name,who.role,
   jsonb_build_object('number',subs,'late',coalesce((d->>'late')::boolean,false)));
 elsif tg_op='INSERT' then
  insert into public.fc_marking_log(session_id,learner,event,actor,actor_name,actor_role) values(new.session_id,new.email,'started',who.email,who.name,who.role);
 elsif jsonb_array_length(coalesce(d->'feedbackHistory','[]'))>jsonb_array_length(coalesce(o->'feedbackHistory','[]')) then
  insert into public.fc_marking_log(session_id,learner,event,actor,actor_name,actor_role,detail) values(new.session_id,new.email,
   case when d->>'status'='revision_requested' then 'revision_requested' else 'returned' end,who.email,who.name,who.role,
   jsonb_build_object('scores',d->'published'->'scores','feedback',d->'published'->'feedback','previous',case when jsonb_typeof(o->'published')='object' then o->'published'->'scores' end,'afterContest',contested));
 elsif jsonb_array_length(coalesce(d->'responseHistory','[]'))>jsonb_array_length(coalesce(o->'responseHistory','[]')) then
  insert into public.fc_marking_log(session_id,learner,event,actor,actor_name,actor_role,detail) values(new.session_id,new.email,d->'learnerResponse'->>'status',who.email,who.name,who.role,
   jsonb_build_object('scores',d->'published'->'scores')||case when d->'learnerResponse'->>'status'='contested' then jsonb_build_object('message',d->'learnerResponse'->'message') else '{}'::jsonb end);
 elsif o->>'status'='returned' and d->>'status'='submitted' then
  insert into public.fc_marking_log(session_id,learner,event,actor,actor_name,actor_role,detail) values(new.session_id,new.email,'reopened',who.email,who.name,who.role,
   jsonb_build_object('scores',o->'published'->'scores','afterContest',contested));
 elsif d->>'status'='submitted' and (d->'scores' is distinct from o->'scores' or d->'feedback' is distinct from o->'feedback') then
  insert into public.fc_marking_log(session_id,learner,event,actor,actor_name,actor_role,detail) values(new.session_id,new.email,'marking_saved',who.email,who.name,who.role,
   jsonb_build_object('scores',d->'scores'));
 end if;
 return new;
end $$;

-- Fill in what is already known about earlier work, once.
insert into public.fc_marking_log(session_id,learner,at,event,actor,actor_name,actor_role,detail)
select session_id,learner,at,event,actor,actor_name,actor_role,detail||'{"backfilled":true}' from (
 select r.session_id,r.email learner,(h.v->>'submittedAt')::timestamptz at,'submitted' event,m.email actor,m.name actor_name,m.role actor_role,
  jsonb_build_object('number',h.n,'late',h.n=jsonb_array_length(r.data->'history') and coalesce((r.data->>'late')::boolean,false)) detail
 from public.fc_responses r join public.fc_members m on m.email=r.email cross join lateral jsonb_array_elements(coalesce(r.data->'history','[]')) with ordinality h(v,n)
 union all
 -- Feedback followed by another submission (before any other feedback), or still waiting for one, was a request for revision.
 select r.session_id,r.email,(f.v->>'returnedAt')::timestamptz,
  case when exists(select 1 from jsonb_array_elements(coalesce(r.data->'history','[]')) h where (h->>'submittedAt')::timestamptz>(f.v->>'returnedAt')::timestamptz
     and (h->>'submittedAt')::timestamptz<coalesce((r.data->'feedbackHistory'->(f.n::int)->>'returnedAt')::timestamptz,'infinity'))
   or (f.n=jsonb_array_length(r.data->'feedbackHistory') and r.data->>'status'='revision_requested') then 'revision_requested' else 'returned' end,
  f.v->'markedBy'->>'email',f.v->'markedBy'->>'name',f.v->'markedBy'->>'role',
  jsonb_build_object('scores',f.v->'scores','feedback',f.v->'feedback','previous',case when f.n>1 then r.data->'feedbackHistory'->(f.n::int-2)->'scores' end,
   'afterContest',exists(select 1 from jsonb_array_elements(coalesce(r.data->'responseHistory','[]')) c where f.n>1 and c->>'status'='contested' and c->>'returnedAt'=r.data->'feedbackHistory'->(f.n::int-2)->>'returnedAt'))
 from public.fc_responses r cross join lateral jsonb_array_elements(coalesce(r.data->'feedbackHistory','[]')) with ordinality f(v,n)
 union all
 select r.session_id,r.email,(c.v->>'at')::timestamptz,c.v->>'status',m.email,m.name,m.role,
  jsonb_build_object('scores',(select f->'scores' from jsonb_array_elements(coalesce(r.data->'feedbackHistory','[]')) f where f->>'returnedAt'=c.v->>'returnedAt' limit 1))
  ||case when c.v->>'status'='contested' then jsonb_build_object('message',c.v->'message') else '{}'::jsonb end
 from public.fc_responses r join public.fc_members m on m.email=r.email cross join lateral jsonb_array_elements(coalesce(r.data->'responseHistory','[]')) with ordinality c(v,n)
) x where not exists(select 1 from public.fc_marking_log) order by at;

drop trigger if exists fc_log_marking on public.fc_responses;
create trigger fc_log_marking after insert or update on public.fc_responses for each row execute function fc_private.log_marking();

-- The admin reads the trail for one learner's work in one session.
create or replace function public.fc_marking_trail(p_session text,p_email text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member();
begin
 if m.role<>'admin' then raise exception 'Only the admin can see the marking audit trail' using errcode='42501';end if;
 return (select coalesce(jsonb_agg(jsonb_build_object('at',l.at,'event',l.event,'by',l.actor,'name',l.actor_name,'role',l.actor_role,'detail',l.detail) order by l.at,l.id),'[]')
  from public.fc_marking_log l where l.session_id=p_session and l.learner=lower(p_email));
end $$;

revoke all on all functions in schema fc_private from public,anon,authenticated;
revoke all on function public.fc_marking_trail(text,text) from public,anon,authenticated;
grant execute on function public.fc_marking_trail(text,text) to authenticated;
commit;
