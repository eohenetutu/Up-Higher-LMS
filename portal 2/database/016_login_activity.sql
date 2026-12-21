-- 016: learner login activity for the admin (owner's update list, item 9: logins and time on the portal).
-- Run once, after 015. It adds to the database and changes no learner, submission, mark, register or review.
--
-- What it adds:
--   * fc_visits: one line for each time a learner uses the portal: when it began, when they were last active, how long
--     they were active, and whether it began with a sign-in code. No pages, answers, device or location are recorded.
--     Archiving a learner keeps the lines; deleting a learner permanently (fc_manage 'delete_learner') deletes them too.
--   * fc_visit_beat(resume): the portal calls this about once a minute while a learner is using it. Learners only, and only
--     for themselves. The server's own clock decides the times, and one call can add at most 90 seconds.
--   * fc_activity() and fc_activity_learner(email): the admin reads the log. Teachers and learners cannot.
-- A learner who stays signed in does not enter a code each time, so visits and code sign-ins are counted separately.
begin;

create table if not exists public.fc_visits (
 id bigint generated always as identity primary key,
 email text not null references public.fc_members(email) on update cascade on delete cascade,
 started_at timestamptz not null default now(), last_seen_at timestamptz not null default now(),
 active_seconds integer not null default 0 check(active_seconds>=0), signed_in boolean not null default false
);
create index if not exists fc_visits_learner on public.fc_visits(email,started_at desc);
alter table public.fc_visits enable row level security;
revoke all on public.fc_visits from public,anon,authenticated;

-- p_resume: true when the learner has just opened or come back to the portal, so the time since the last call is not counted.
-- A visit ends after 30 minutes without activity, or when the learner signs in again.
create or replace function public.fc_visit_beat(p_resume boolean default false) returns void language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); v public.fc_visits; signin timestamptz;
begin
 if m.role<>'learner' then return;end if;
 -- One at a time for each learner, so two open tabs cannot start two visits or count the same minute twice.
 perform 1 from public.fc_members where email=m.email for update;
 select last_sign_in_at into signin from auth.users where id=auth.uid();
 select * into v from public.fc_visits where email=m.email order by started_at desc,id desc limit 1;
 if v.id is null or v.last_seen_at<clock_timestamp()-interval '30 minutes' or signin>v.started_at then
  insert into public.fc_visits(email,started_at,last_seen_at,signed_in)
   values(m.email,clock_timestamp(),clock_timestamp(),coalesce(signin>coalesce(v.started_at,clock_timestamp()-interval '10 minutes'),false));
 else
  update public.fc_visits set last_seen_at=clock_timestamp(),
   active_seconds=active_seconds+case when coalesce(p_resume,true) then 0 else greatest(0,least(90,round(extract(epoch from clock_timestamp()-v.last_seen_at))::int)) end
   where id=v.id;
 end if;
end $$;

create or replace function public.fc_activity() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member();
begin
 if m.role<>'admin' then raise exception 'Only the admin can see login activity' using errcode='42501';end if;
 return jsonb_build_object('since',(select min(started_at) from public.fc_visits),'learners',(
  select coalesce(jsonb_agg(jsonb_build_object('email',l.email,'name',l.name,'active',l.active,'dropped',l.dropped_at is not null,
    'lastSeen',v.last_seen,'lastSignIn',u.last_sign_in_at,
    'd7',jsonb_build_object('visits',v.n7,'signIns',v.s7,'seconds',v.t7),
    'd30',jsonb_build_object('visits',v.n30,'signIns',v.s30,'seconds',v.t30),
    'all',jsonb_build_object('visits',v.n,'signIns',v.s,'seconds',v.t)) order by v.last_seen desc nulls last,lower(l.name),l.email),'[]')
  from public.fc_members l left join auth.users u on lower(u.email)=l.email
  cross join lateral (select max(last_seen_at) last_seen,count(*) n,count(*) filter(where signed_in) s,coalesce(sum(active_seconds),0) t,
    count(*) filter(where started_at>now()-interval '7 days') n7,count(*) filter(where signed_in and started_at>now()-interval '7 days') s7,coalesce(sum(active_seconds) filter(where started_at>now()-interval '7 days'),0) t7,
    count(*) filter(where started_at>now()-interval '30 days') n30,count(*) filter(where signed_in and started_at>now()-interval '30 days') s30,coalesce(sum(active_seconds) filter(where started_at>now()-interval '30 days'),0) t30
   from public.fc_visits where email=l.email) v
  where l.role='learner'));
end $$;

-- One learner's visits, newest first (the latest 200).
create or replace function public.fc_activity_learner(p_email text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member();
begin
 if m.role<>'admin' then raise exception 'Only the admin can see login activity' using errcode='42501';end if;
 return (select coalesce(jsonb_agg(jsonb_build_object('startedAt',started_at,'lastSeen',last_seen_at,'seconds',active_seconds,'signedIn',signed_in) order by started_at desc,id desc),'[]')
  from (select * from public.fc_visits where email=lower(trim(p_email)) order by started_at desc,id desc limit 200) x);
end $$;

revoke all on function public.fc_visit_beat(boolean),public.fc_activity(),public.fc_activity_learner(text) from public,anon,authenticated;
grant execute on function public.fc_visit_beat(boolean),public.fc_activity(),public.fc_activity_learner(text) to authenticated;
commit;
