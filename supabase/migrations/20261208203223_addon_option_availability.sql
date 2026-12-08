begin;

alter table public.addon_options
  add column if not exists is_active boolean not null default true;

comment on column public.addon_options.is_active is
  'Define se esta borda, acompanhamento ou adicional aparece e pode ser comprado no cardápio.';

commit;
