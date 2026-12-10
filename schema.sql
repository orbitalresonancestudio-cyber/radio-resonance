-- Resonance Core — rádio pública compartilhada (Supabase Free)
-- Cole inteiro no Supabase > SQL Editor > Run. Idempotente na maior parte.
create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default 'Artista',
  role text not null default 'user' check (role in ('user','admin')),
  can_publish boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.tracks (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles(id) on delete cascade,
  title text not null,
  artist text not null,
  genre text not null default 'Outro',
  storage_path text not null unique,
  duration_seconds int,
  status text not null default 'queued' check (status in ('queued','playing','played','removed')),
  created_at timestamptz not null default now()
);
create index if not exists tracks_queue_idx on public.tracks(status, created_at);

create table if not exists public.radio_state (
  id int primary key check (id = 1),
  is_on boolean not null default true,
  current_track_id uuid references public.tracks(id) on delete set null,
  started_at timestamptz,
  updated_at timestamptz not null default now()
);
insert into public.radio_state(id) values (1) on conflict (id) do nothing;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.profiles where id = auth.uid() and role = 'admin');
$$;
create or replace function public.can_publish() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.profiles where id = auth.uid() and can_publish);
$$;

alter table public.profiles enable row level security;
alter table public.tracks enable row level security;
alter table public.radio_state enable row level security;

drop policy if exists profiles_read on public.profiles;
create policy profiles_read on public.profiles for select using (true);
drop policy if exists profiles_insert_own on public.profiles;
create policy profiles_insert_own on public.profiles for insert
  with check (id = auth.uid() and role = 'user' and can_publish = true);
drop policy if exists profiles_admin_update on public.profiles;
create policy profiles_admin_update on public.profiles for update
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists tracks_read on public.tracks;
create policy tracks_read on public.tracks for select
  using (status <> 'removed' or owner_id = auth.uid() or public.is_admin());
drop policy if exists tracks_insert_own on public.tracks;
create policy tracks_insert_own on public.tracks for insert
  with check (owner_id = auth.uid() and status = 'queued' and public.can_publish());
drop policy if exists tracks_admin_update on public.tracks;
create policy tracks_admin_update on public.tracks for update
  using (public.is_admin()) with check (public.is_admin());
drop policy if exists tracks_delete on public.tracks;
create policy tracks_delete on public.tracks for delete
  using (public.is_admin() or (owner_id = auth.uid() and status = 'queued'));

drop policy if exists radio_read on public.radio_state;
create policy radio_read on public.radio_state for select using (true);
drop policy if exists radio_admin_update on public.radio_state;
create policy radio_admin_update on public.radio_state for update
  using (public.is_admin()) with check (public.is_admin());

-- Bucket de áudio: público para tocar, escrita só do dono autorizado. Limite 20 MB/faixa.
insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('radio-audio','radio-audio', true, 20971520,
        array['audio/mpeg','audio/mp3','audio/wav','audio/x-wav','audio/ogg','audio/mp4','audio/aac','audio/flac'])
on conflict (id) do update set public = true, file_size_limit = 20971520;

drop policy if exists radio_audio_read on storage.objects;
create policy radio_audio_read on storage.objects for select
  using (bucket_id = 'radio-audio');
drop policy if exists radio_audio_insert on storage.objects;
create policy radio_audio_insert on storage.objects for insert
  with check (bucket_id = 'radio-audio'
              and (storage.foldername(name))[1] = auth.uid()::text
              and public.can_publish());
drop policy if exists radio_audio_delete on storage.objects;
create policy radio_audio_delete on storage.objects for delete
  using (bucket_id = 'radio-audio'
         and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- Realtime para fila/estado chegarem sem recarregar.
do $$ begin
  alter publication supabase_realtime add table public.tracks;
exception when duplicate_object then null; end $$;
do $$ begin
  alter publication supabase_realtime add table public.radio_state;
exception when duplicate_object then null; end $$;

-- DEPOIS que o Marcos criar a conta dele no site, promover SÓ ele a ADM master:
-- update public.profiles set role='admin'
-- where id = (select id from auth.users where email = 'EMAIL_DO_MARCOS');
