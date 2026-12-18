-- AI Care Notes starter schema.
-- Fictional/demo data only. Apply via Supabase CLI or SQL Editor.

create extension if not exists pgcrypto;

create table if not exists public.care_visits (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  service_user_label text not null default 'Demo service user',
  visit_date date not null default current_date,
  notes text,
  transcript text,
  ai_summary jsonb,
  status text not null default 'draft'
    check (status in ('draft', 'reviewed', 'approved')),
  audio_storage_path text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists care_visits_user_date_idx
  on public.care_visits (user_id, visit_date desc);

alter table public.care_visits enable row level security;

drop policy if exists "Users can read own visits" on public.care_visits;
create policy "Users can read own visits"
  on public.care_visits for select
  to authenticated
  using (auth.uid() = user_id);

drop policy if exists "Users can create own visits" on public.care_visits;
create policy "Users can create own visits"
  on public.care_visits for insert
  to authenticated
  with check (auth.uid() = user_id);

drop policy if exists "Users can update own visits" on public.care_visits;
create policy "Users can update own visits"
  on public.care_visits for update
  to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

-- Private bucket. Files are stored under {auth.uid()}/{visit_id}.m4a.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('visit-audio', 'visit-audio', false, 15728640,
        array['audio/mp4', 'audio/m4a', 'audio/aac', 'audio/mpeg', 'audio/wav'])
on conflict (id) do update set
  public = false,
  file_size_limit = 15728640,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "Users upload own visit audio" on storage.objects;
create policy "Users upload own visit audio"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'visit-audio'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "Users read own visit audio" on storage.objects;
create policy "Users read own visit audio"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'visit-audio'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "Users update own visit audio" on storage.objects;
create policy "Users update own visit audio"
  on storage.objects for update
  to authenticated
  using (
    bucket_id = 'visit-audio'
    and (storage.foldername(name))[1] = auth.uid()::text
  )
  with check (
    bucket_id = 'visit-audio'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "Users delete own visit audio" on storage.objects;
create policy "Users delete own visit audio"
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'visit-audio'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists care_visits_updated_at on public.care_visits;
create trigger care_visits_updated_at
before update on public.care_visits
for each row execute function public.set_updated_at();
