-- 018: the next live class, with the Google Meet link (owner's suggestions list, item 2).
-- Run once, after 017. It adds to the database and changes no learner, submission, mark, register or review.
--
-- The class is weekly, so the admin sets the usual day, time and link once and the date moves on by itself.
-- When a week is different, the admin moves that one class (next_mode 'moved') or says the time is still to be
-- confirmed ('tbc'). After a moved class the usual day returns; 'tbc' stays until the admin changes it.
-- Times are Ghana time. A class counts as the next one until 90 minutes after it starts, so late joiners keep the link.
--
-- fc_next_class(): anyone enrolled reads it. fc_set_class(data): the admin changes it.
begin;

create table if not exists public.fc_class (
 id boolean primary key default true check(id),
 usual_day smallint check(usual_day between 0 and 6), usual_time time, link text check(link is null or length(link)<=300),
 next_mode text not null default 'usual' check(next_mode in ('usual','moved','tbc')),
 moved_at timestamptz, replaces timestamptz, note text check(note is null or length(note)<=300), note_until timestamptz,
 updated_at timestamptz not null default now(), updated_by text,
 check((usual_day is null)=(usual_time is null)), check(next_mode<>'moved' or moved_at is not null)
);
alter table public.fc_class enable row level security;
revoke all on public.fc_class from public,anon,authenticated;

-- The first usual class that has not finished at time t. Sunday is day 0.
create or replace function fc_private.usual_class(p_day smallint,p_time time,t timestamptz) returns timestamptz language sql stable set search_path='' as $$
 select min(x.at) from (select ((t at time zone 'Africa/Accra')::date+n+p_time) at time zone 'Africa/Accra' at from generate_series(-1,8) n
  where extract(dow from (t at time zone 'Africa/Accra')::date+n)=p_day) x where x.at+interval '90 minutes'>t
$$;
-- The class a one-off date stands in for is skipped, so moving Saturday's class to Thursday does not leave Saturday showing.
create or replace function fc_private.next_class(c public.fc_class,t timestamptz) returns timestamptz language sql stable set search_path='' as $$
 select case when c.next_mode='tbc' then null
  when c.next_mode='moved' and c.moved_at+interval '90 minutes'>t then c.moved_at
  when c.next_mode='moved' then fc_private.usual_class(c.usual_day,c.usual_time,greatest(t,c.replaces+interval '90 minutes'))
  else fc_private.usual_class(c.usual_day,c.usual_time,t) end
$$;

create or replace function public.fc_next_class() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); c public.fc_class; moved boolean;
begin
 select * into c from public.fc_class;
 if not found then return jsonb_build_object('mode','unset');end if;
 moved:=c.next_mode='moved' and c.moved_at+interval '90 minutes'>now();
 return jsonb_build_object('mode',case when moved then 'moved' when c.next_mode='tbc' then 'tbc' when c.usual_day is null then 'unset' else 'usual' end,
  'at',fc_private.next_class(c,now()),'usualDay',c.usual_day,'usualTime',to_char(c.usual_time,'HH24:MI'),'link',c.link,
  'note',case when c.note_until is null or c.note_until>now() then c.note end,'updatedAt',c.updated_at);
end $$;

create or replace function public.fc_set_class(p_data jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); o public.fc_class; c public.fc_class; pending boolean;
begin
 if m.role<>'admin' then raise exception 'Only the admin can change the class time' using errcode='42501';end if;
 if p_data is null or jsonb_typeof(p_data)<>'object' or length(p_data::text)>5000 then raise exception 'Invalid request';end if;
 select * into o from public.fc_class for update;
 c.id:=true;c.updated_at:=now();c.updated_by:=m.email;
 begin
  c.usual_day:=nullif(p_data->>'usualDay','')::smallint;c.usual_time:=nullif(p_data->>'usualTime','')::time;
  c.moved_at:=case when p_data->>'mode'='moved' then nullif(p_data->>'movedAt','')::timestamptz end;
 exception when others then raise exception 'Check the day and time';end;
 if (c.usual_day is null)<>(c.usual_time is null) then raise exception 'Choose both the usual day and the usual time';end if;
 if c.usual_day not between 0 and 6 then raise exception 'Check the day and time';end if;
 c.link:=nullif(trim(coalesce(p_data->>'link','')),'');
 if c.link is not null and (length(c.link)>300 or c.link !~ '^https://[^[:space:]<>"'']+$') then raise exception 'Enter the full meeting link, starting with https://';end if;
 c.next_mode:=p_data->>'mode';
 if c.next_mode is null or c.next_mode not in ('usual','moved','tbc') then raise exception 'Choose when the next class is';end if;
 if c.next_mode='usual' and c.usual_day is null then raise exception 'Choose the usual day and time, or say the next class is to be confirmed';end if;
 pending:=coalesce(o.next_mode='moved' and o.moved_at+interval '90 minutes'>now(),false);
 if c.next_mode='moved' then
  if c.moved_at is null then raise exception 'Choose the new date and time';end if;
  if c.moved_at<=now() then raise exception 'The new date and time must be in the future';end if;
  -- Correcting a move that has not happened yet still stands in for the same usual class.
  c.replaces:=case when pending and o.replaces is not null then o.replaces
   else fc_private.usual_class(c.usual_day,c.usual_time,greatest(now(),case when o.next_mode='moved' then o.replaces+interval '90 minutes' end)) end;
 elsif c.next_mode='usual' and o.next_mode='moved' and not pending then
  -- A class held early still counts as that week's class after an unrelated change, such as a new link.
  c.next_mode:='moved';c.moved_at:=o.moved_at;c.replaces:=o.replaces;
 end if;
 c.note:=nullif(trim(coalesce(p_data->>'note','')),'');
 if length(c.note)>300 then raise exception 'Keep the message to 300 characters';end if;
 -- A message belongs to the class it was written for and disappears after it.
 c.note_until:=case when c.note is not null then fc_private.next_class(c,now())+interval '90 minutes' end;
 delete from public.fc_class where id; -- Supabase refuses a DELETE without WHERE from signed-in users
 insert into public.fc_class select c.*;
 return public.fc_next_class();
end $$;

revoke all on all functions in schema fc_private from public,anon,authenticated;
revoke all on function public.fc_next_class(),public.fc_set_class(jsonb) from public,anon,authenticated;
grant execute on function public.fc_next_class(),public.fc_set_class(jsonb) to authenticated;
commit;
