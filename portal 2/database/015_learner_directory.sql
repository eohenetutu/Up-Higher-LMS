-- 015: admin-only learner directory (owner's update list, item 8).
-- Run once, after 014. It adds to the database and changes no learner, submission, mark, register or review.
--
-- What it adds:
--   * fc_learner_details: a learner's date of birth and phone number. They sit in their own table, apart from fc_members,
--     so no existing teacher or learner view can return them by accident. Archiving a learner keeps the row; deleting a
--     learner permanently (fc_manage 'delete_learner') deletes it too.
--   * fc_directory(): every learner with date of birth, age, phone, teacher and enrolment date. Admin only.
--   * fc_my_details(): the signed-in learner's own date of birth and phone, and nobody else's.
--   * fc_save_details(): a learner saves their own details; the admin can fill in or correct any learner's.
--     Teachers can neither read nor change them.
-- Names keep the owner's rule: each person changes only their own name.
begin;

create table if not exists public.fc_learner_details (
 email text primary key references public.fc_members(email) on update cascade on delete cascade,
 dob date, phone text check(phone is null or length(phone)<=25),
 updated_at timestamptz not null default now(), updated_by text not null
);
alter table public.fc_learner_details enable row level security;
revoke all on public.fc_learner_details from public,anon,authenticated;

create or replace function public.fc_directory() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); today date:=(now() at time zone 'Africa/Accra')::date;
begin
 if m.role<>'admin' then raise exception 'Only the admin can see the learner directory' using errcode='42501';end if;
 return (select coalesce(jsonb_agg(jsonb_build_object('email',l.email,'name',l.name,'active',l.active,'dropped',l.dropped_at is not null,
   'droppedAt',l.dropped_at,'addedAt',l.added_at,'teacher',l.teacher,'teacherName',t.name,
   'dob',d.dob,'age',extract(year from age(today,d.dob))::int,'phone',d.phone,'updatedAt',d.updated_at,'updatedBy',u.name,'updatedBySelf',d.updated_by=l.email) order by lower(l.name),l.email),'[]')
  from public.fc_members l left join public.fc_members t on t.email=l.teacher
   left join public.fc_learner_details d on d.email=l.email left join public.fc_members u on u.email=d.updated_by
  where l.role='learner');
end $$;

create or replace function public.fc_my_details() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member();
begin
 if m.role<>'learner' then raise exception 'Only learners have these details' using errcode='42501';end if;
 return coalesce((select jsonb_build_object('dob',dob,'phone',phone) from public.fc_learner_details where email=m.email),'{"dob":null,"phone":null}'::jsonb);
end $$;

-- p_data: {dob:'YYYY-MM-DD' or '', phone:'...' or ''}, plus {email} when the admin saves for a learner. Empty clears a detail.
create or replace function public.fc_save_details(p_data jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); e text; b date; ph text; digits int; today date:=(now() at time zone 'Africa/Accra')::date;
begin
 if p_data is null or jsonb_typeof(p_data)<>'object' or length(p_data::text)>2000 or not (p_data ? 'dob' and p_data ? 'phone') then raise exception 'Invalid request';end if;
 if m.role='learner' then
  e:=m.email;
  if p_data ? 'email' and lower(trim(coalesce(p_data->>'email','')))<>e then raise exception 'You can only change your own details' using errcode='42501';end if;
 elsif m.role='admin' then
  e:=lower(trim(coalesce(p_data->>'email','')));
  if not exists(select 1 from public.fc_members where email=e and role='learner') then raise exception 'Choose an enrolled learner';end if;
 else raise exception 'Only the learner or the admin can change these details' using errcode='42501';end if;
 if nullif(trim(p_data->>'dob'),'') is not null then
  if trim(p_data->>'dob') !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Enter a valid date of birth';end if;
  begin b:=trim(p_data->>'dob')::date; exception when others then raise exception 'Enter a valid date of birth'; end;
  if b>today-interval '5 years' or b<today-interval '110 years' then raise exception 'Check the date of birth: that year does not look right';end if;
 end if;
 ph:=nullif(regexp_replace(trim(coalesce(p_data->>'phone','')),'\s+',' ','g'),'');
 if ph is not null then
  digits:=length(regexp_replace(ph,'\D','','g'));
  if ph !~ '^\+?[0-9 ()-]+$' or length(ph)>25 or digits not between 7 and 15 then raise exception 'Enter a valid phone number, for example 024 000 0000 or +233 24 000 0000';end if;
 end if;
 insert into public.fc_learner_details(email,dob,phone,updated_by) values(e,b,ph,m.email)
  on conflict(email) do update set dob=excluded.dob,phone=excluded.phone,updated_at=now(),updated_by=excluded.updated_by;
 return case when m.role='admin' then public.fc_directory() else public.fc_my_details() end;
end $$;

revoke all on function public.fc_directory(),public.fc_my_details(),public.fc_save_details(jsonb) from public,anon,authenticated;
grant execute on function public.fc_directory(),public.fc_my_details(),public.fc_save_details(jsonb) to authenticated;
commit;
