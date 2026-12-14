-- BrandWield backend inside the shared auditbuilder Supabase project.
-- Generated from supabase/migrations/* by renaming public -> brandwield and
-- private -> brandwield_private, so nothing touches another app's schemas.
-- Clean start: no data carried over from the paused brandwield project.

create schema if not exists brandwield;
create schema if not exists brandwield_private;
set local search_path = brandwield, extensions;

-- ===== from 0001_core.sql =====
-- BrandWield core schema
-- Loop: collect -> store -> (profile gap / market gap) -> generate -> publish

-- pgcrypto: not needed, gen_random_uuid is core

create type source_kind as enum ('owner_input','web_scrape','ai_inference','customer_inbox');
create type run_status as enum ('queued','running','done','failed');
create type fact_status as enum ('proposed','confirmed','rejected');
create type gap_kind as enum ('profile','market');
create type gap_status as enum ('open','snoozed','dismissed','resolved');
create type offer_status as enum ('proposed','approved','rejected','live');
create type content_status as enum ('draft','approved','queued','published','archived');
create type platform as enum ('facebook','linkedin','instagram','x','email','blog');

create table brands (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  name text not null,
  website_url text,
  industry text,
  one_liner text,
  logo_url text,
  primary_color text,
  locations text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on brands (owner_id);

-- the checklist that defines a complete profile; profile gaps are required
-- defs with no confirmed fact behind them
create table field_defs (
  key text primary key,
  category text not null,
  label text not null,
  help text,
  required boolean not null default false,
  multi boolean not null default false,
  sort int not null default 0
);

create table sources (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references brands(id) on delete cascade,
  kind source_kind not null,
  label text not null,
  url text,
  config jsonb not null default '{}'::jsonb,
  last_run_at timestamptz,
  created_at timestamptz not null default now()
);
create index on sources (brand_id);

create table brand_facts (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references brands(id) on delete cascade,
  field_key text not null references field_defs(key) on delete cascade,
  value text not null,
  status fact_status not null default 'proposed',
  confidence numeric(3,2),
  source_id uuid references sources(id) on delete set null,
  source_kind source_kind not null default 'owner_input',
  evidence jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on brand_facts (brand_id, field_key);
create index on brand_facts (brand_id, status);

create table messages (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references brands(id) on delete cascade,
  source_id uuid references sources(id) on delete set null,
  channel text not null default 'manual',
  sender text,
  subject text,
  body text not null,
  received_at timestamptz not null default now(),
  intent text,
  created_at timestamptz not null default now()
);
create index on messages (brand_id, received_at desc);

create table gaps (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references brands(id) on delete cascade,
  kind gap_kind not null,
  field_key text references field_defs(key) on delete set null,
  title text not null,
  detail text,
  suggestion text,
  demand_count int not null default 0,
  evidence jsonb not null default '[]'::jsonb,
  status gap_status not null default 'open',
  created_at timestamptz not null default now(),
  resolved_at timestamptz
);
create index on gaps (brand_id, status, kind);

create table offers (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references brands(id) on delete cascade,
  gap_id uuid references gaps(id) on delete set null,
  name text not null,
  description text,
  price text,
  status offer_status not null default 'proposed',
  announced boolean not null default false,
  created_at timestamptz not null default now()
);
create index on offers (brand_id, status);

create table campaigns (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references brands(id) on delete cascade,
  name text not null,
  objective text,
  offer_id uuid references offers(id) on delete set null,
  starts_on date,
  ends_on date,
  created_at timestamptz not null default now()
);
create index on campaigns (brand_id);

create table content_items (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references brands(id) on delete cascade,
  campaign_id uuid references campaigns(id) on delete set null,
  platform platform not null default 'linkedin',
  title text,
  body text not null,
  hashtags text,
  status content_status not null default 'draft',
  scheduled_for timestamptz,
  published_at timestamptz,
  grounded_in jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on content_items (brand_id, status, scheduled_for);

create table schedules (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references brands(id) on delete cascade,
  platform platform not null,
  days_of_week int[] not null default '{2,4}',
  time_of_day time not null default '09:00',
  timezone text not null default 'America/New_York',
  active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (brand_id, platform)
);

create table runs (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references brands(id) on delete cascade,
  kind text not null,
  status run_status not null default 'queued',
  detail jsonb not null default '{}'::jsonb,
  error text,
  started_at timestamptz not null default now(),
  finished_at timestamptz
);
create index on runs (brand_id, started_at desc);

-- provider keys are written and read only by the edge functions
create table provider_keys (
  user_id uuid primary key references auth.users(id) on delete cascade,
  provider text not null default 'anthropic',
  ciphertext text not null,
  iv text not null,
  last4 text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create or replace function touch_updated_at() returns trigger
language plpgsql as $$
begin new.updated_at = now(); return new; end $$;

create trigger t_brands_touch before update on brands for each row execute function touch_updated_at();
create trigger t_facts_touch before update on brand_facts for each row execute function touch_updated_at();
create trigger t_content_touch before update on content_items for each row execute function touch_updated_at();
create trigger t_keys_touch before update on provider_keys for each row execute function touch_updated_at();

-- ===== from 0002_rls.sql =====
create or replace function owns_brand(b uuid)
returns boolean language sql stable security definer set search_path = brandwield as $$
  select exists (select 1 from brands where id = b and owner_id = auth.uid());
$$;

alter table brands           enable row level security;
alter table sources          enable row level security;
alter table brand_facts      enable row level security;
alter table messages         enable row level security;
alter table gaps             enable row level security;
alter table offers           enable row level security;
alter table campaigns        enable row level security;
alter table content_items    enable row level security;
alter table schedules        enable row level security;
alter table runs             enable row level security;
alter table provider_keys    enable row level security;
alter table field_defs       enable row level security;

create policy brands_select on brands for select to authenticated using (owner_id = auth.uid());
create policy brands_insert on brands for insert to authenticated with check (owner_id = auth.uid());
create policy brands_update on brands for update to authenticated using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy brands_delete on brands for delete to authenticated using (owner_id = auth.uid());

do $$
declare t text;
begin
  foreach t in array array['sources','brand_facts','messages','gaps','offers','campaigns','content_items','schedules','runs']
  loop
    execute format('create policy %1$s_select on %1$s for select to authenticated using (owns_brand(brand_id));', t);
    execute format('create policy %1$s_insert on %1$s for insert to authenticated with check (owns_brand(brand_id));', t);
    execute format('create policy %1$s_update on %1$s for update to authenticated using (owns_brand(brand_id)) with check (owns_brand(brand_id));', t);
    execute format('create policy %1$s_delete on %1$s for delete to authenticated using (owns_brand(brand_id));', t);
  end loop;
end $$;

create policy field_defs_select on field_defs for select to authenticated using (true);

-- provider_keys deliberately has no client policies: only the service role
-- inside the edge functions can read or write ciphertext.

-- ===== from 0003_field_defs.sql =====
-- The checklist that defines a complete brand profile.
insert into field_defs (key, category, label, help, required, multi, sort) values
('legal_name','Identity','Legal business name','The name on the paperwork, if it differs from the trading name.',false,false,10),
('trading_name','Identity','Trading name','What customers actually call you.',true,false,20),
('one_liner','Identity','One-line description','What you do, in a sentence a stranger would understand.',true,false,30),
('founded_year','Identity','Year founded',null,false,false,40),
('owner_story','Identity','Founder story','Why this business exists. The single richest source of post material.',true,false,50),
('mission','Identity','Mission or promise',null,false,false,60),
('services','Offer','Services or products','One per fact. What you sell.',true,true,110),
('pricing','Offer','Pricing or price range','Even a range. Customers ask this more than anything else.',true,true,120),
('service_area','Offer','Service area','Where you will and will not travel.',true,false,130),
('lead_times','Offer','Lead time or availability',null,false,false,140),
('guarantees','Offer','Guarantees, warranty or returns',null,false,false,150),
('differentiators','Offer','What makes you different','Why someone picks you over the place down the road.',true,true,160),
('ideal_customer','Audience','Ideal customer',null,true,false,210),
('customer_problems','Audience','Problems you solve','One per fact.',true,true,220),
('objections','Audience','Common objections','What people hesitate over before buying.',false,true,230),
('competitors','Audience','Named competitors',null,false,true,240),
('reviews_summary','Proof','What reviews say','Themes from Google, Yelp, elsewhere.',false,false,310),
('case_examples','Proof','Notable jobs or clients',null,false,true,320),
('credentials','Proof','Licences, certifications, awards',null,false,true,330),
('team','Proof','Team members worth naming',null,false,true,340),
('tone','Voice','Tone of voice','Formal, blunt, warm, funny. Pick words you would actually use.',true,false,410),
('vocabulary','Voice','Words you use','House terms and phrases.',false,true,420),
('banned_words','Voice','Words to never use','The corporate filler that makes you cringe.',false,true,430),
('post_examples','Voice','Past posts worth imitating',null,false,true,440),
('hours','Operations','Opening hours',null,true,false,510),
('contact_phone','Operations','Phone number',null,true,false,520),
('contact_email','Operations','Contact email',null,true,false,530),
('address','Operations','Address',null,false,false,540),
('booking_url','Operations','Booking or quote link',null,false,false,550),
('social_handles','Operations','Social profiles','One per fact, with the platform name.',false,true,560),
('seasonality','Calendar','Busy and slow seasons','Drives when campaigns should run.',false,false,610),
('recurring_events','Calendar','Recurring events or promos',null,false,true,620),
('announcements','Calendar','Anything coming up','New hires, new kit, new location.',false,true,630)
on conflict (key) do nothing;

-- ===== from 0004_gap_engine.sql =====
-- Profile gap loop: every required field with no confirmed fact is an open gap.
create or replace function refresh_profile_gaps(p_brand uuid)
returns table (opened int, resolved int)
language plpgsql security invoker set search_path = brandwield as $$
declare v_opened int := 0; v_resolved int := 0;
begin
  if not owns_brand(p_brand) then
    raise exception 'not your brand';
  end if;

  with fixed as (
    update gaps g set status = 'resolved', resolved_at = now()
    where g.brand_id = p_brand and g.kind = 'profile' and g.status = 'open'
      and exists (select 1 from brand_facts f
                  where f.brand_id = p_brand and f.field_key = g.field_key and f.status = 'confirmed')
    returning 1
  ) select count(*) into v_resolved from fixed;

  with missing as (
    insert into gaps (brand_id, kind, field_key, title, detail, suggestion)
    select p_brand, 'profile', d.key,
           'Missing: ' || d.label,
           coalesce(d.help, 'The brand record has no confirmed value for ' || d.label || '.'),
           'Add ' || d.label || ' so generated content can use it.'
    from field_defs d
    where d.required
      and not exists (select 1 from brand_facts f
                      where f.brand_id = p_brand and f.field_key = d.key and f.status = 'confirmed')
      and not exists (select 1 from gaps g
                      where g.brand_id = p_brand and g.kind = 'profile' and g.field_key = d.key
                        and g.status in ('open','snoozed'))
    returning 1
  ) select count(*) into v_opened from missing;

  return query select v_opened, v_resolved;
end $$;

create or replace view brand_completeness with (security_invoker = true) as
select b.id as brand_id,
       count(*) filter (where d.required) as required_total,
       count(*) filter (where d.required and f.field_key is not null) as required_filled,
       count(*) filter (where f.field_key is not null) as fields_filled,
       count(*) as fields_total
from brands b
cross join field_defs d
left join lateral (
  select distinct bf.field_key from brand_facts bf
  where bf.brand_id = b.id and bf.field_key = d.key and bf.status = 'confirmed'
) f on true
group by b.id;

-- ===== from 0004b_harden.sql =====
-- Keep the RLS helper out of the API-exposed schema so PostgREST cannot call
-- it as an endpoint, while policies (which reference it by oid) keep working.
create schema if not exists brandwield_private;
grant usage on schema brandwield_private to authenticated, service_role;
alter function brandwield.owns_brand(uuid) set schema brandwield_private;
grant execute on function brandwield_private.owns_brand(uuid) to authenticated, service_role;
revoke execute on function brandwield_private.owns_brand(uuid) from anon, public;

create or replace function touch_updated_at() returns trigger
language plpgsql set search_path = brandwield as $$
begin new.updated_at = now(); return new; end $$;

-- ===== from 0005_modules.sql =====
-- A brand profile is assembled from modules, and which modules a business
-- starts with depends on what kind of business it is.
create table field_groups (
  key text primary key,
  label text not null,
  blurb text,
  sort int not null default 0
);

create table industries (
  key text primary key,
  label text not null,
  blurb text,
  sort int not null default 0
);

-- tier 0 = on from day one, 1 = the natural next step, 2 = for later
create table industry_modules (
  industry_key text not null references industries(key) on delete cascade,
  group_key text not null references field_groups(key) on delete cascade,
  tier smallint not null default 1,
  sort int not null default 0,
  primary key (industry_key, group_key)
);

create table brand_modules (
  brand_id uuid not null references brands(id) on delete cascade,
  group_key text not null references field_groups(key) on delete cascade,
  enabled_at timestamptz not null default now(),
  primary key (brand_id, group_key)
);

alter table brands add column industry_key text references industries(key);
alter table field_defs add column group_key text references field_groups(key);

-- ===== from 0006_fact_history.sql =====
-- Every field carries its own audit trail: what changed, from what to what,
-- when, and which source is responsible. Written by trigger so it cannot be
-- bypassed by the app or by an edge function.
create type fact_action as enum ('proposed','added','edited','confirmed','rejected','removed');

create table fact_history (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references brands(id) on delete cascade,
  field_key text not null,
  fact_id uuid,
  action fact_action not null,
  from_value text,
  to_value text,
  source_kind source_kind,
  source_id uuid,
  actor uuid,
  at timestamptz not null default now()
);
create index on fact_history (brand_id, field_key, at desc);
create index on fact_history (brand_id, at desc);

create or replace function record_fact_history() returns trigger
language plpgsql security definer set search_path = brandwield as $$
begin
  if tg_op = 'INSERT' then
    insert into fact_history (brand_id, field_key, fact_id, action, from_value, to_value, source_kind, source_id, actor)
    values (new.brand_id, new.field_key, new.id,
            (case when new.status = 'confirmed' then 'added' else 'proposed' end)::fact_action,
            null, new.value, new.source_kind, new.source_id, auth.uid());
    return new;

  elsif tg_op = 'UPDATE' then
    if new.value is distinct from old.value then
      insert into fact_history (brand_id, field_key, fact_id, action, from_value, to_value, source_kind, source_id, actor)
      values (new.brand_id, new.field_key, new.id, 'edited'::fact_action, old.value, new.value, new.source_kind, new.source_id, auth.uid());
    end if;
    if new.status is distinct from old.status then
      insert into fact_history (brand_id, field_key, fact_id, action, from_value, to_value, source_kind, source_id, actor)
      values (new.brand_id, new.field_key, new.id,
              (case new.status when 'confirmed' then 'confirmed' when 'rejected' then 'rejected' else 'proposed' end)::fact_action,
              old.status::text, new.status::text, new.source_kind, new.source_id, auth.uid());
    end if;
    return new;

  else
    insert into fact_history (brand_id, field_key, fact_id, action, from_value, to_value, source_kind, source_id, actor)
    values (old.brand_id, old.field_key, old.id, 'removed'::fact_action, old.value, null, old.source_kind, old.source_id, auth.uid());
    return old;
  end if;
end $$;

create trigger t_facts_history
after insert or update or delete on brand_facts
for each row execute function record_fact_history();

-- history is read only to clients; only the trigger writes it
alter table fact_history enable row level security;
create policy fact_history_select on fact_history
  for select to authenticated using (brandwield_private.owns_brand(brand_id));

alter table brand_modules enable row level security;
create policy brand_modules_select on brand_modules for select to authenticated using (brandwield_private.owns_brand(brand_id));
create policy brand_modules_insert on brand_modules for insert to authenticated with check (brandwield_private.owns_brand(brand_id));
create policy brand_modules_delete on brand_modules for delete to authenticated using (brandwield_private.owns_brand(brand_id));

alter table field_groups enable row level security;
alter table industries enable row level security;
alter table industry_modules enable row level security;
create policy field_groups_select on field_groups for select to authenticated using (true);
create policy industries_select on industries for select to authenticated using (true);
create policy industry_modules_select on industry_modules for select to authenticated using (true);

-- ===== from 0007_seed_modules.sql =====
insert into field_groups (key, label, blurb, sort) values
('identity','Identity','Who the business is and why it exists.',10),
('offer','What you sell','Services, products, pricing and what makes you different.',20),
('audience','Who you serve','The customer, their problems and their hesitations.',30),
('operations','Contact and hours','How people reach you and when.',40),
('voice','Voice','How this business writes, in its own words.',50),
('proof','Proof','Reviews, credentials and work worth pointing at.',60),
('calendar','Calendar','Seasons, recurring events and what is coming up.',70),
('team','Team','The people customers deal with.',80),
('promotions','Offers and promotions','Current deals, loyalty and referrals.',90),
('faq','Questions customers ask','The things people ask before they buy.',100),
('locations','Locations','Premises, parking and access.',110),
('listings','Listings and neighborhoods','Property types, areas covered and how a sale runs.',200),
('re_license','License and brokerage','License, brokerage and designations.',210),
('inventory','Inventory','What is on the lot and what moves.',220),
('financing','Financing and trade-in','How customers pay and what you take in part exchange.',230),
('service_dept','Service department','Servicing, parts and loaners.',240),
('emergency','Emergency and callouts','Out of hours work and how fast you get there.',250),
('licensing','Licenses and insurance','Trade licenses, insurance and bonding.',260),
('projects','Projects and portfolio','Job types, past work and permits.',270),
('menu','Menu','Dishes, drinks, dietary options and price point.',280),
('reservations','Reservations and events','Booking, private hire and catering.',290),
('catalog','Product catalog','Categories, brands carried and bestsellers.',300),
('shipping','Shipping and returns','Delivery terms and how returns work.',310),
('practice_areas','Practice areas','Matter types, engagement model and fees.',320),
('clinical','Treatments and insurance','What you treat, what you accept, how to start.',330),
('classes','Classes and memberships','Timetable, tiers and trial offers.',340),
('salon_services','Service menu','Treatments, stylists and booking lead time.',350)
on conflict (key) do nothing;

insert into industries (key, label, blurb, sort) values
('home_services','Home services and trades','Plumbing, HVAC, electrical, landscaping, cleaning.',10),
('real_estate','Real estate','Agents, brokerages and property management.',20),
('auto','Auto dealership and repair','Sales, servicing and body shops.',30),
('food','Restaurant, cafe and food','Anywhere people eat or order from.',40),
('retail','Retail and ecommerce','Shops and online stores.',50),
('professional','Professional services','Law, accounting, consulting, agencies.',60),
('health','Health, dental and wellness','Clinics and practices.',70),
('beauty','Salon, spa and barber','Hair, nails, skin, grooming.',80),
('fitness','Gym and fitness','Studios, gyms and coaches.',90),
('construction','Construction and contracting','Builders, remodellers and specialty trades.',100),
('other','Something else','The universal profile with nothing industry specific bolted on.',999)
on conflict (key) do nothing;

-- every industry gets the universal modules
insert into industry_modules (industry_key, group_key, tier, sort)
select i.key, m.group_key, m.tier, m.sort
from industries i
cross join (values
  ('identity',0,10),('offer',0,20),('audience',0,30),('operations',0,40),
  ('voice',1,50),('proof',1,60),('calendar',1,70),
  ('team',2,80),('promotions',2,90),('faq',2,100),('locations',2,110)
) as m(group_key, tier, sort)
on conflict do nothing;

-- industry specific additions
insert into industry_modules (industry_key, group_key, tier, sort) values
('real_estate','listings',0,200),
('real_estate','re_license',1,210),
('auto','inventory',0,200),
('auto','financing',1,210),
('auto','service_dept',2,220),
('home_services','emergency',0,200),
('home_services','licensing',1,210),
('home_services','projects',2,220),
('construction','projects',0,200),
('construction','licensing',1,210),
('food','menu',0,200),
('food','reservations',1,210),
('retail','catalog',0,200),
('retail','shipping',1,210),
('professional','practice_areas',0,200),
('health','clinical',0,200),
('beauty','salon_services',0,200),
('fitness','classes',0,200)
on conflict do nothing;

-- a few industries lean on universal modules earlier than the default
update industry_modules set tier = 1 where industry_key in ('professional','health') and group_key = 'team';
update industry_modules set tier = 1 where industry_key in ('food','beauty','fitness','retail') and group_key = 'locations';
update industry_modules set tier = 1 where industry_key in ('retail','food') and group_key = 'promotions';

-- existing fields move into modules, then the column that replaced them goes
update field_defs set group_key = 'identity'   where key in ('legal_name','trading_name','one_liner','founded_year','owner_story','mission');
update field_defs set group_key = 'offer'      where key in ('services','pricing','service_area','lead_times','guarantees','differentiators');
update field_defs set group_key = 'audience'   where key in ('ideal_customer','customer_problems','objections','competitors');
update field_defs set group_key = 'proof'      where key in ('reviews_summary','case_examples','credentials');
update field_defs set group_key = 'team'       where key in ('team');
update field_defs set group_key = 'voice'      where key in ('tone','vocabulary','banned_words','post_examples');
update field_defs set group_key = 'operations' where key in ('hours','contact_phone','contact_email','address','booking_url','social_handles');
update field_defs set group_key = 'calendar'   where key in ('seasonality','recurring_events','announcements');

alter table field_defs alter column group_key set not null;
alter table field_defs drop column category;

-- fields belonging to the expansion and industry modules
insert into field_defs (key, group_key, label, help, required, multi, sort) values
('team_bios','team','Who does what','One per person. Name, role, and one thing worth saying about them.',false,true,810),
('hiring','team','Roles you are hiring for',null,false,true,820),
('current_promos','promotions','Running promotions','What it is, what it saves, when it ends.',false,true,910),
('loyalty','promotions','Loyalty or repeat customer deal',null,false,false,920),
('referral_offer','promotions','Referral offer',null,false,false,930),
('faq_items','faq','Questions you answer every week','One per fact. Question and the honest answer.',false,true,1010),
('policies','faq','Policies worth stating','Cancellation, deposits, rescheduling.',false,true,1020),
('locations_list','locations','Locations','One per site, with what is different about each.',false,true,1110),
('parking','locations','Parking and getting there',null,false,false,1120),
('accessibility','locations','Accessibility',null,false,false,1130),
('listing_types','listings','Property types you handle','Single family, condo, multi family, land, commercial.',true,true,2010),
('neighborhoods','listings','Neighborhoods and towns you cover','One per fact. Naming them is what makes local content work.',true,true,2020),
('price_bands','listings','Typical price range',null,false,false,2030),
('buyer_process','listings','How working with a buyer runs',null,false,false,2040),
('seller_process','listings','How a listing runs, start to close',null,false,false,2050),
('recent_sales','listings','Recent sales worth mentioning','One per fact, no addresses you do not have permission to use.',false,true,2060),
('license_number','re_license','License number',null,true,false,2110),
('brokerage','re_license','Brokerage',null,true,false,2120),
('designations','re_license','Designations','ABR, CRS, GRI and the like.',false,true,2130),
('makes_carried','inventory','Makes you carry',null,true,true,2210),
('new_or_used','inventory','New, used or both',null,true,false,2220),
('inventory_size','inventory','Rough inventory size',null,false,false,2230),
('popular_models','inventory','What actually moves','One per fact.',false,true,2240),
('warranty_terms','inventory','Warranty terms',null,false,false,2250),
('financing_options','financing','Financing you offer',null,true,true,2310),
('trade_in','financing','Trade in policy',null,false,false,2320),
('credit_help','financing','Help for weaker credit',null,false,false,2330),
('service_offered','service_dept','Servicing you do','One per fact.',false,true,2410),
('service_hours','service_dept','Service department hours',null,false,false,2420),
('loaner_policy','service_dept','Loaner or courtesy car policy',null,false,false,2430),
('emergency_callouts','emergency','Do you take emergency callouts',null,true,false,2510),
('response_time','emergency','Typical response time','The single most asked question in the trades.',true,false,2520),
('after_hours_pricing','emergency','Out of hours pricing',null,false,false,2530),
('trade_licenses','licensing','Trade licenses held',null,true,true,2610),
('insurance','licensing','Insurance carried',null,false,false,2620),
('bonded','licensing','Bonded',null,false,false,2630),
('project_types','projects','Types of job you take','One per fact.',true,true,2710),
('portfolio_examples','projects','Past jobs worth showing','One per fact. What it was, where, what was hard about it.',false,true,2720),
('permits_handled','projects','Permits you handle',null,false,false,2730),
('menu_highlights','menu','Dishes worth naming','One per fact.',true,true,2810),
('dietary_options','menu','Dietary options','Vegetarian, vegan, gluten free, halal, kosher.',true,true,2820),
('price_point','menu','Price point',null,false,false,2830),
('drinks','menu','Drinks worth naming',null,false,true,2840),
('reservation_policy','reservations','Reservation policy',null,true,false,2910),
('private_events','reservations','Private hire and events',null,false,false,2920),
('catering','reservations','Catering',null,false,false,2930),
('product_categories','catalog','Product categories','One per fact.',true,true,3010),
('brands_carried','catalog','Brands you carry',null,false,true,3020),
('bestsellers','catalog','Bestsellers',null,false,true,3030),
('shipping_terms','shipping','Shipping terms',null,true,false,3110),
('returns_policy','shipping','Returns policy',null,true,false,3120),
('order_lead_time','shipping','Order lead time',null,false,false,3130),
('practice_list','practice_areas','Practice areas','One per fact.',true,true,3210),
('matter_types','practice_areas','Typical matters or engagements',null,false,true,3220),
('fee_structure','practice_areas','Fee structure','Hourly, fixed fee, retainer, contingency.',true,false,3230),
('treatments','clinical','Treatments offered','One per fact.',true,true,3310),
('insurance_accepted','clinical','Insurance accepted',null,true,true,3320),
('new_patient_process','clinical','How a new patient gets started',null,false,false,3330),
('class_types','classes','Class types','One per fact.',true,true,3410),
('membership_tiers','classes','Membership tiers','One per fact, with the price.',true,true,3420),
('trial_offer','classes','Trial or intro offer',null,false,false,3430),
('salon_service_list','salon_services','Services offered','One per fact, with the price where you can.',true,true,3510),
('booking_lead_time','salon_services','How far ahead people book',null,false,false,3520)
on conflict (key) do nothing;

-- ===== from 0008_module_engine.sql =====
-- Gaps only ever come from modules the brand has actually turned on, so the
-- profile never opens with fifty demands.
create or replace function brandwield.refresh_profile_gaps(p_brand uuid)
returns table (opened int, resolved int)
language plpgsql security invoker set search_path = brandwield, brandwield_private as $$
declare v_opened int := 0; v_resolved int := 0;
begin
  if not brandwield_private.owns_brand(p_brand) then raise exception 'not your brand'; end if;

  with fixed as (
    update gaps g set status = 'resolved', resolved_at = now()
    where g.brand_id = p_brand and g.kind = 'profile' and g.status = 'open'
      and (
        exists (select 1 from brand_facts f
                where f.brand_id = p_brand and f.field_key = g.field_key and f.status = 'confirmed')
        or not exists (select 1 from field_defs d
                       join brand_modules bm on bm.group_key = d.group_key and bm.brand_id = p_brand
                       where d.key = g.field_key)
      )
    returning 1
  ) select count(*) into v_resolved from fixed;

  with missing as (
    insert into gaps (brand_id, kind, field_key, title, detail, suggestion)
    select p_brand, 'profile', d.key,
           'Missing: ' || d.label,
           coalesce(d.help, 'The brand record has no confirmed value for ' || d.label || '.'),
           'Add ' || d.label || ' so generated content can use it.'
    from field_defs d
    join brand_modules bm on bm.group_key = d.group_key and bm.brand_id = p_brand
    where d.required
      and not exists (select 1 from brand_facts f
                      where f.brand_id = p_brand and f.field_key = d.key and f.status = 'confirmed')
      and not exists (select 1 from gaps g
                      where g.brand_id = p_brand and g.kind = 'profile' and g.field_key = d.key
                        and g.status in ('open','snoozed'))
    returning 1
  ) select count(*) into v_opened from missing;

  return query select v_opened, v_resolved;
end $$;

-- Create a brand against an industry preset and switch on its day one modules.
create or replace function brandwield.create_brand(p_name text, p_website text, p_industry text)
returns uuid
language plpgsql security invoker set search_path = brandwield, brandwield_private as $$
declare v_id uuid;
begin
  if coalesce(trim(p_name), '') = '' then raise exception 'a brand needs a name'; end if;

  insert into brands (owner_id, name, website_url, industry_key)
  values (auth.uid(), trim(p_name), nullif(trim(coalesce(p_website,'')), ''), p_industry)
  returning id into v_id;

  insert into brand_modules (brand_id, group_key)
  select v_id, im.group_key from industry_modules im
  where im.industry_key = p_industry and im.tier = 0
  on conflict do nothing;

  perform refresh_profile_gaps(v_id);
  return v_id;
end $$;

-- Turn a module on or off, keeping gaps honest either way.
create or replace function brandwield.set_module(p_brand uuid, p_group text, p_on boolean)
returns void
language plpgsql security invoker set search_path = brandwield, brandwield_private as $$
begin
  if not brandwield_private.owns_brand(p_brand) then raise exception 'not your brand'; end if;
  if p_on then
    insert into brand_modules (brand_id, group_key) values (p_brand, p_group) on conflict do nothing;
  else
    delete from brand_modules where brand_id = p_brand and group_key = p_group;
  end if;
  perform refresh_profile_gaps(p_brand);
end $$;

-- One row per module available to a brand, with enough to drive the whole
-- "grow your profile" panel without the client doing arithmetic. A module is
-- ready to suggest once the day one modules are 70% filled, or as soon as
-- something already collected belongs in it.
create or replace function brandwield.brand_module_status(p_brand uuid)
returns table (
  group_key text, label text, blurb text, tier smallint, sort int,
  enabled boolean, fields_total int, fields_filled int,
  required_total int, required_filled int, proposed_facts int, ready boolean
)
language plpgsql security invoker set search_path = brandwield, brandwield_private as $$
declare v_core_pct numeric;
begin
  if not brandwield_private.owns_brand(p_brand) then raise exception 'not your brand'; end if;

  select case when count(*) filter (where d.required) = 0 then 1
              else count(*) filter (where d.required and c.hit is not null)::numeric
                   / count(*) filter (where d.required)
         end
    into v_core_pct
  from brands b
  join industry_modules im on im.industry_key = b.industry_key and im.tier = 0
  join field_defs d on d.group_key = im.group_key
  left join lateral (
    select 1 as hit from brand_facts f
    where f.brand_id = p_brand and f.field_key = d.key and f.status = 'confirmed' limit 1
  ) c on true
  where b.id = p_brand;

  return query
  select g.key, g.label, g.blurb, im.tier, im.sort,
         bm.brand_id is not null,
         count(d.key)::int,
         count(cf.hit)::int,
         count(d.key) filter (where d.required)::int,
         count(cf.hit) filter (where d.required)::int,
         coalesce(sum(pf.n), 0)::int,
         (im.tier = 0 or coalesce(v_core_pct, 0) >= 0.7 or coalesce(sum(pf.n), 0) > 0)
  from brands b
  join industry_modules im on im.industry_key = b.industry_key
  join field_groups g on g.key = im.group_key
  join field_defs d on d.group_key = g.key
  left join brand_modules bm on bm.brand_id = p_brand and bm.group_key = g.key
  left join lateral (
    select 1 as hit where exists (
      select 1 from brand_facts f
      where f.brand_id = p_brand and f.field_key = d.key and f.status = 'confirmed')
  ) cf on true
  left join lateral (
    select count(*) as n from brand_facts f
    where f.brand_id = p_brand and f.field_key = d.key and f.status = 'proposed'
  ) pf on true
  where b.id = p_brand
  group by g.key, g.label, g.blurb, im.tier, im.sort, bm.brand_id
  order by im.tier, im.sort;
end $$;

-- The fields worth offering a collector for this brand: everything its
-- industry can hold, whether or not the module is switched on yet. A value
-- found for a module the owner has not added becomes the reason to add it.
create or replace function brandwield.industry_fields(p_brand uuid)
returns table (
  key text, label text, help text, required boolean, multi boolean,
  group_key text, group_label text, enabled boolean, sort int
)
language sql security invoker set search_path = brandwield, brandwield_private as $$
  select d.key, d.label, d.help, d.required, d.multi,
         g.key, g.label, bm.brand_id is not null, d.sort
  from brands b
  join industry_modules im on im.industry_key = b.industry_key
  join field_groups g on g.key = im.group_key
  join field_defs d on d.group_key = g.key
  left join brand_modules bm on bm.brand_id = b.id and bm.group_key = g.key
  where b.id = p_brand and brandwield_private.owns_brand(p_brand)
  order by im.tier, im.sort, d.sort;
$$;

revoke execute on function brandwield.refresh_profile_gaps(uuid) from anon, public;
revoke execute on function brandwield.create_brand(text, text, text) from anon, public;
revoke execute on function brandwield.set_module(uuid, text, boolean) from anon, public;
revoke execute on function brandwield.brand_module_status(uuid) from anon, public;
revoke execute on function brandwield.industry_fields(uuid) from anon, public;

grant execute on function brandwield.refresh_profile_gaps(uuid) to authenticated;
grant execute on function brandwield.create_brand(text, text, text) to authenticated;
grant execute on function brandwield.set_module(uuid, text, boolean) to authenticated;
grant execute on function brandwield.brand_module_status(uuid) to authenticated;
grant execute on function brandwield.industry_fields(uuid) to authenticated;

-- ===== from 0009_integrations.sql =====
-- A source is not a receipt for one run. It is a standing integration with
-- its own settings: what it captures, how often, and how much it is trusted.
alter table sources
  add column name text,
  add column status text not null default 'active',
  add column schedule text not null default 'manual',
  add column scope jsonb not null default '[]'::jsonb,
  add column min_confidence numeric(3,2) not null default 0,
  add column auto_confirm boolean not null default false,
  add column next_run_at timestamptz,
  add column run_count int not null default 0;

comment on column sources.scope is 'Array of field_group keys this integration may write to. Empty array means every module the industry allows.';
comment on column sources.schedule is 'manual | daily | weekly | monthly. Stored intent; automatic runs are not wired up yet.';
comment on column sources.min_confidence is 'Values the model returns below this confidence are discarded rather than proposed.';
comment on column sources.auto_confirm is 'When true, values at or above min_confidence land confirmed instead of waiting for review.';

update sources set name = label where name is null;
alter table sources alter column name set not null;

-- the inbox and the inference integration are one per brand
create unique index sources_one_inbox_per_brand on sources (brand_id) where kind = 'customer_inbox';
create unique index sources_one_inference_per_brand on sources (brand_id) where kind = 'ai_inference';

create or replace function brandwield.next_due(p_schedule text, p_from timestamptz default now())
returns timestamptz language sql immutable as $$
  select case p_schedule
    when 'daily'   then p_from + interval '1 day'
    when 'weekly'  then p_from + interval '7 days'
    when 'monthly' then p_from + interval '1 month'
    else null
  end;
$$;

-- Count a run against an integration and work out when it is next due.
create or replace function brandwield.bump_integration(p_source uuid)
returns void
language plpgsql security invoker set search_path = brandwield, brandwield_private as $$
begin
  update sources s
  set run_count = s.run_count + 1,
      last_run_at = now(),
      next_run_at = next_due(s.schedule, now())
  where s.id = p_source and brandwield_private.owns_brand(s.brand_id);
end $$;

revoke execute on function brandwield.bump_integration(uuid) from anon, public;
grant execute on function brandwield.bump_integration(uuid) to authenticated;

-- Keep next_run_at honest whenever the schedule or status changes.
create or replace function sync_next_run() returns trigger
language plpgsql set search_path = brandwield as $$
begin
  if new.schedule is distinct from old.schedule or new.status is distinct from old.status then
    new.next_run_at := case when new.status = 'active'
                            then next_due(new.schedule, coalesce(new.last_run_at, now()))
                            else null end;
  end if;
  return new;
end $$;

create trigger t_sources_next_run before update on sources
for each row execute function sync_next_run();

-- Existing rows were one per run. Collapse them into one integration per
-- brand, kind and url, keeping the facts pointed at the survivor.
with ranked as (
  select id, brand_id, kind, url,
         row_number() over (partition by brand_id, kind, coalesce(url,'') order by created_at) as rn,
         first_value(id) over (partition by brand_id, kind, coalesce(url,'') order by created_at) as keep_id
  from sources
)
update brand_facts f set source_id = r.keep_id
from ranked r where f.source_id = r.id and r.rn > 1;

delete from sources s using (
  select id, row_number() over (partition by brand_id, kind, coalesce(url,'') order by created_at) as rn
  from sources
) r where s.id = r.id and r.rn > 1;

-- ===== from 0010_extract_mode.sql =====
-- Rules first, model second. A website integration can run purely on rules
-- (no API key, no tokens), rules then a model pass for what rules missed, or
-- the model alone.
alter table sources
  add column extract_mode text not null default 'assisted';

comment on column sources.extract_mode is 'rules | assisted | ai. rules uses the deterministic harvester only; assisted runs the harvester then asks the model for whatever is still empty; ai skips the harvester.';

update sources set extract_mode = 'assisted' where kind = 'web_scrape';
update sources set extract_mode = 'ai' where kind in ('owner_input', 'ai_inference');

-- ===== from 0011_providers.sql =====
-- Integrations are named platforms, not four generic buckets. A provider is a
-- catalogue entry: what the platform is, which way information actually gets
-- out of it today, and whether that way is built or still a paste.

create table source_providers (
  key         text primary key,
  label       text not null,
  kind        source_kind not null,
  category    text not null,          -- inbox | social | reviews | web | owner | ai
  blurb       text not null,
  ingest      text not null,          -- webhook | feed | scrape | paste | upload
  live        boolean not null default true,
  setup       text,                   -- what the owner has to do, in one paragraph
  url_hint    text,                   -- placeholder for the url field, when it has one
  doc_url     text,
  sort        int not null default 100
);

comment on table source_providers is 'Catalogue of platforms an integration can be created from. Global, read only to clients.';
comment on column source_providers.ingest is 'How information actually arrives: webhook (the platform posts to us), feed (we read RSS/Atom/JSON), scrape (we read public pages with rules), paste (the owner pastes), upload (the owner uploads a file).';
comment on column source_providers.live is 'False means the native path is not built yet and the integration falls back to pasting. Say so in the UI rather than pretending.';

alter table source_providers enable row level security;
create policy "providers readable" on source_providers for select to authenticated using (true);

-- A source now points at a provider, and webhook sources carry their own secret.
alter table sources
  add column provider text references source_providers(key),
  add column ingest_token text;

create unique index sources_ingest_token on sources (ingest_token) where ingest_token is not null;
comment on column sources.ingest_token is 'Per integration secret in the inbound webhook URL. The ingest function authenticates on this alone, so it is a credential.';

-- Only inference stays one per brand. A business can have Gmail and Slack and
-- a contact form all at once, and three web scrapes on three sites.
drop index if exists sources_one_inbox_per_brand;
create unique index sources_one_provider_per_brand
  on sources (brand_id, provider, coalesce(url, ''))
  where provider is not null;

-- Messages gain provenance and a direction, because a customer question and a
-- post the brand published are not the same kind of evidence.
alter table messages
  add column provider text,
  add column direction text not null default 'inbound',
  add column external_id text,
  add column permalink text,
  add column author_handle text,
  add column meta jsonb not null default '{}'::jsonb;

comment on column messages.direction is 'inbound = someone said this to the business, feeds the market gap loop. outbound = the business published it, feeds voice inference.';
create unique index messages_external_id on messages (source_id, external_id) where external_id is not null;
create index messages_direction on messages (brand_id, direction, received_at desc);

-- A fresh secret for one integration. Returns the new token to the owner once.
create or replace function brandwield.rotate_ingest_token(p_source uuid)
returns text
language plpgsql security invoker set search_path = brandwield, brandwield_private as $$
declare v_token text;
begin
  -- pgcrypto lives in the extensions schema on Supabase and this function pins
  -- search_path to public on purpose. gen_random_uuid is core, so two of them
  -- make a 64 character hex token without reaching for an extension.
  v_token := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  update sources s set ingest_token = v_token
  where s.id = p_source and brandwield_private.owns_brand(s.brand_id);
  if not found then raise exception 'not your integration'; end if;
  return v_token;
end $$;

revoke execute on function brandwield.rotate_ingest_token(uuid) from anon, public;
grant execute on function brandwield.rotate_ingest_token(uuid) to authenticated;

-- Every webhook integration gets a token the moment it is created.
create or replace function mint_ingest_token() returns trigger
language plpgsql set search_path = brandwield as $$
begin
  if new.ingest_token is null
     and exists (select 1 from source_providers p where p.key = new.provider and p.ingest = 'webhook')
  then
    new.ingest_token := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  end if;
  return new;
end $$;

create trigger t_sources_mint_token before insert on sources
for each row execute function mint_ingest_token();

-- ------------------------------------------------------------ the catalogue

insert into source_providers (key, label, kind, category, blurb, ingest, live, setup, url_hint, sort) values
-- client communication ------------------------------------------------------
('gmail','Gmail','customer_inbox','inbox','Customer email. Every question a customer ever asked, which is where market gaps come from.','webhook',true,'Forward the mail you want read to the ingest URL using a Gmail filter and a Zapier, Make or Apps Script step that POSTs the message as JSON. Nothing is read from your mailbox that you do not send.',null,10),
('outlook','Outlook and Microsoft 365','customer_inbox','inbox','The same, for a Microsoft mailbox.','webhook',true,'Build a Power Automate flow on new mail arrival and POST the message to the ingest URL.',null,11),
('email_any','Any other mailbox','customer_inbox','inbox','IMAP, Zoho, Fastmail, a shared support address.','webhook',true,'Point any automation that can send an HTTP POST at the ingest URL.',null,12),
('slack','Slack','customer_inbox','inbox','Channels where clients talk to you, or a shared channel with a customer.','webhook',true,'Slack Workflow Builder: add a Send a webhook step to a message trigger and paste the ingest URL. No Slack app or scopes needed.',null,13),
('teams','Microsoft Teams','customer_inbox','inbox','Client chats and channel posts in Teams.','webhook',true,'Power Automate has a Teams trigger and an HTTP action. Point the HTTP action at the ingest URL.',null,14),
('discord','Discord','customer_inbox','inbox','Community servers where customers ask before they buy.','webhook',true,'Any Discord bot or automation that can POST JSON works. Send the message text and author.',null,15),
('intercom','Intercom','customer_inbox','inbox','Live chat conversations.','webhook',true,'Intercom webhooks: subscribe to conversation events and set the ingest URL as the endpoint.',null,16),
('front','Front','customer_inbox','inbox','Shared inbox conversations.','webhook',true,'Front rules can call a webhook. Point it at the ingest URL.',null,17),
('zendesk','Zendesk','customer_inbox','inbox','Support tickets.','webhook',true,'Zendesk trigger with a Notify active webhook action, targeting the ingest URL.',null,18),
('helpscout','Help Scout','customer_inbox','inbox','Support conversations.','webhook',true,'Help Scout apps and webhooks both post JSON. Use the ingest URL as the callback.',null,19),
('crisp','Crisp','customer_inbox','inbox','Website live chat.','webhook',true,'Crisp web hooks, message:send event, ingest URL as the target.',null,20),
('hubspot','HubSpot','customer_inbox','inbox','Form submissions and conversation inbox.','webhook',true,'HubSpot workflows have a webhook action. Send the contact message to the ingest URL.',null,21),
('twilio_sms','SMS by Twilio','customer_inbox','inbox','Texts from customers.','webhook',true,'Set the ingest URL as the messaging webhook on your Twilio number. Form encoded posts are understood.',null,22),
('whatsapp','WhatsApp Business','customer_inbox','inbox','WhatsApp messages from customers.','webhook',true,'Route WhatsApp Cloud API messages through your own handler or an automation tool and POST them to the ingest URL.',null,23),
('contact_form','Website contact form','customer_inbox','inbox','The form on your own site. The single highest signal source there is.','webhook',true,'Most form tools post to a URL on submit. Paste the ingest URL there. Webflow, Framer, Netlify, Formspree and plain HTML posts all work.',null,24),
('typeform','Typeform','customer_inbox','inbox','Enquiry and qualification forms.','webhook',true,'Typeform Connect, webhooks, ingest URL as the endpoint.',null,25),
('calendly','Calendly','customer_inbox','inbox','What people write when they book.','webhook',true,'Calendly webhook subscription on invitee.created.',null,26),
('phone_notes','Phone call notes','customer_inbox','inbox','What people ask on the phone, in your own words.','paste',true,'Paste them. One call per block.',null,27),
-- social --------------------------------------------------------------------
('youtube','YouTube','web_scrape','social','Your channel. Titles and descriptions are your own voice, at length.','feed',true,'Paste your channel URL. YouTube publishes an Atom feed for every channel and no key is needed.','youtube.com/@yourchannel',40),
('reddit','Reddit','web_scrape','social','A subreddit or your own posts. Good for what people ask before they buy.','feed',true,'Paste a subreddit or user URL. Reddit serves RSS on any listing.','reddit.com/r/yourtown',41),
('mastodon','Mastodon','web_scrape','social','Your posts on any Mastodon server.','feed',true,'Paste your profile URL. Every Mastodon profile has an RSS feed.','mastodon.social/@you',42),
('bluesky','Bluesky','web_scrape','social','Your Bluesky posts.','feed',true,'Paste your profile URL.','bsky.app/profile/you.bsky.social',43),
('substack','Substack','web_scrape','social','Your newsletter, which is usually the truest sample of how you write.','feed',true,'Paste the publication URL.','you.substack.com',44),
('medium','Medium','web_scrape','social','Articles you have published.','feed',true,'Paste your Medium profile or publication URL.','medium.com/@you',45),
('blog_rss','Blog or newsletter feed','web_scrape','social','Any site that publishes RSS, Atom or JSON Feed. Most do, quietly.','feed',true,'Paste the site URL and the feed is discovered from the page, or paste the feed URL directly.','example.com/blog',46),
('podcast','Podcast','web_scrape','social','Episode titles and show notes.','feed',true,'Paste the RSS feed URL from your host.','feeds.example.com/show.xml',47),
('instagram','Instagram','web_scrape','social','Posts and DMs. Meta gates both behind app review, so this is a paste for now.','paste',false,'Paste captions from recent posts, or DMs, one per block. When the Meta app review lands this becomes native.','instagram.com/you',48),
('facebook_page','Facebook Page','web_scrape','social','Page posts, reviews and Messenger.','paste',false,'Paste posts or reviews for now. Messenger can already arrive natively through a contact form or automation webhook.','facebook.com/yourpage',49),
('linkedin_page','LinkedIn','web_scrape','social','Company page or personal posts.','paste',false,'LinkedIn has no public feed and its API is closed to most apps. Paste posts, one per block.','linkedin.com/company/you',50),
('x_twitter','X','web_scrape','social','Your posts and replies.','paste',false,'X removed free API access and public RSS. Paste posts for now.','x.com/you',51),
('tiktok','TikTok','web_scrape','social','Captions from your videos.','paste',false,'Paste captions, one per block.','tiktok.com/@you',52),
('threads','Threads','web_scrape','social','Threads posts.','paste',false,'Paste posts, one per block.','threads.net/@you',53),
('pinterest','Pinterest','web_scrape','social','Board and pin descriptions.','feed',true,'Paste your profile URL. Pinterest serves RSS on profiles and boards.','pinterest.com/you',54),
-- reviews -------------------------------------------------------------------
('google_business','Google Business Profile','web_scrape','reviews','Hours, categories, attributes and what reviewers actually say.','scrape',true,'Paste your Maps or business profile URL and the rules read whatever the page exposes. Anything blocked can be pasted.','g.page/yourbusiness',60),
('yelp','Yelp','web_scrape','reviews','Categories, price band, hours and review themes.','scrape',true,'Paste your Yelp page URL. Yelp blocks readers sometimes, in which case paste the page text.','yelp.com/biz/you',61),
('trustpilot','Trustpilot','web_scrape','reviews','Rating, volume and recurring complaints.','scrape',true,'Paste your Trustpilot page URL.','trustpilot.com/review/you.com',62),
('g2','G2','web_scrape','reviews','Software review themes.','paste',false,'G2 blocks automated readers. Paste the review text.','g2.com/products/you',63),
('tripadvisor','Tripadvisor','web_scrape','reviews','Traveller reviews.','paste',false,'Tripadvisor blocks automated readers. Paste the review text.','tripadvisor.com/...',64),
-- web and owner -------------------------------------------------------------
('website','Website','web_scrape','web','Your own site. Rules read schema.org, meta tags and link protocols with no model and no key.','scrape',true,'Paste the URL. It reads the home page and the pages most likely to hold facts.','example.com',1),
('page_paste','Pasted page','owner_input','owner','Any page or document you can copy, including ones that block readers.','paste',true,'Paste the text.',null,70),
('owner_notes','Your own notes','owner_input','owner','What you know that is written down nowhere.','paste',true,'Type or paste it.',null,71),
('ai_inference','Logo and post history','ai_inference','ai','Claude reads the logo file and past posts and infers palette and writing voice.','upload',true,'Upload the logo and paste ten posts.',null,80);

-- Existing rows predate the catalogue. Give them the closest provider.
update sources set provider = 'website'      where provider is null and kind = 'web_scrape';
update sources set provider = 'page_paste'   where provider is null and kind = 'owner_input';
update sources set provider = 'ai_inference' where provider is null and kind = 'ai_inference';
update sources set provider = 'email_any'    where provider is null and kind = 'customer_inbox';

update sources s set ingest_token = replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '')
where s.ingest_token is null
  and exists (select 1 from source_providers p where p.key = s.provider and p.ingest = 'webhook');

-- ===== from 0012_harden.sql =====
-- Two advisor findings, both about functions the API should never see.

-- next_due is pure arithmetic, but an unpinned search_path is still a foothold.
create or replace function brandwield.next_due(p_schedule text, p_from timestamptz default now())
returns timestamptz language sql immutable set search_path = brandwield as $$
  select case p_schedule
    when 'daily'   then p_from + interval '1 day'
    when 'weekly'  then p_from + interval '7 days'
    when 'monthly' then p_from + interval '1 month'
    else null
  end;
$$;

-- record_fact_history is a trigger function, so nothing should be able to reach
-- it over PostgREST. Revoking EXECUTE would work, but moving it out of the
-- exposed schema cannot be undone by a later stray grant. The trigger keeps
-- working because it is bound to the function by OID, the same reasoning that
-- moved owns_brand in 0004b.
create schema if not exists brandwield_private;

create or replace function brandwield_private.record_fact_history() returns trigger
language plpgsql security definer set search_path = brandwield, brandwield_private as $$
begin
  if tg_op = 'INSERT' then
    insert into fact_history (brand_id, field_key, fact_id, action, from_value, to_value, source_kind, source_id, actor)
    values (new.brand_id, new.field_key, new.id,
            (case when new.status = 'confirmed' then 'added' else 'proposed' end)::fact_action,
            null, new.value, new.source_kind, new.source_id, auth.uid());
    return new;

  elsif tg_op = 'UPDATE' then
    if new.value is distinct from old.value then
      insert into fact_history (brand_id, field_key, fact_id, action, from_value, to_value, source_kind, source_id, actor)
      values (new.brand_id, new.field_key, new.id, 'edited'::fact_action, old.value, new.value, new.source_kind, new.source_id, auth.uid());
    end if;
    if new.status is distinct from old.status then
      insert into fact_history (brand_id, field_key, fact_id, action, from_value, to_value, source_kind, source_id, actor)
      values (new.brand_id, new.field_key, new.id,
              (case new.status when 'confirmed' then 'confirmed' when 'rejected' then 'rejected' else 'proposed' end)::fact_action,
              old.status::text, new.status::text, new.source_kind, new.source_id, auth.uid());
    end if;
    return new;

  else
    insert into fact_history (brand_id, field_key, fact_id, action, from_value, to_value, source_kind, source_id, actor)
    values (old.brand_id, old.field_key, old.id, 'removed'::fact_action, old.value, null, old.source_kind, old.source_id, auth.uid());
    return old;
  end if;
end $$;

drop trigger if exists t_facts_history on brand_facts;
create trigger t_facts_history
after insert or update or delete on brand_facts
for each row execute function brandwield_private.record_fact_history();

drop function if exists brandwield.record_fact_history();

-- ===== API access for the new schema =====
-- RLS on every table does the real work; these grants only open the door.
-- anon gets nothing: every screen needs a signed-in user, and the public
-- ingest webhook runs with the service role inside the edge function.
grant usage on schema brandwield to authenticated, service_role;
grant select, insert, update, delete on all tables in schema brandwield to authenticated;
grant all on all tables in schema brandwield to service_role;
grant usage on schema brandwield_private to authenticated, service_role;
alter default privileges in schema brandwield grant select, insert, update, delete on tables to authenticated;
alter default privileges in schema brandwield grant all on tables to service_role;
