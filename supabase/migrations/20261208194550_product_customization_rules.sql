begin;

-- Personalização controlada por produto e por tamanho.
alter table public.products
  add column if not exists allowed_flavor_ids uuid[] not null default '{}'::uuid[],
  add column if not exists allowed_crust_option_ids uuid[] not null default '{}'::uuid[],
  add column if not exists allowed_extra_option_ids uuid[] not null default '{}'::uuid[];

alter table public.product_size_prices
  add column if not exists max_flavors smallint not null default 1,
  add constraint product_size_prices_max_flavors_check check (max_flavors between 1 and 4);

comment on column public.products.allowed_flavor_ids is
  'Sabores que podem ser combinados quando este produto for a pizza principal.';
comment on column public.products.allowed_crust_option_ids is
  'Opções de borda permitidas para este produto.';
comment on column public.products.allowed_extra_option_ids is
  'Adicionais e acompanhamentos permitidos para este produto.';
comment on column public.product_size_prices.max_flavors is
  'Limite de sabores deste produto neste tamanho. 1 desativa a divisão.';

-- Mantém as opções atuais para os produtos já cadastrados.
update public.product_size_prices pp
set max_flavors = greatest(1, least(4, s.max_flavors))::smallint
from public.pizza_sizes s
where s.id = pp.size_id;

update public.products p
set allowed_flavor_ids = case when p.is_pizza then coalesce((
      select array_agg(q.id order by q.display_order, q.id)
      from public.products q
      where q.store_id = p.store_id and q.is_pizza and q.id <> p.id
    ), '{}'::uuid[]) else '{}'::uuid[] end,
    allowed_crust_option_ids = case when p.has_crusts then coalesce((
      select array_agg(o.id order by o.display_order, o.id)
      from public.addon_options o
      join public.addon_groups g on g.id = o.group_id and g.store_id = p.store_id
      where lower(coalesce(g.name, '') || ' ' || coalesce(g.title, '')) ~ '(borda|crust)'
        and (not exists (select 1 from public.addon_group_categories gc where gc.group_id = g.id)
          or exists (select 1 from public.addon_group_categories gc where gc.group_id = g.id and gc.category_id = p.category_id))
    ), '{}'::uuid[]) else '{}'::uuid[] end,
    allowed_extra_option_ids = case when p.has_extras then coalesce((
      select array_agg(o.id order by o.display_order, o.id)
      from public.addon_options o
      join public.addon_groups g on g.id = o.group_id and g.store_id = p.store_id
      where lower(coalesce(g.name, '') || ' ' || coalesce(g.title, '')) ~ '(extra|adicional|acompanha|molho)'
        and not (lower(coalesce(g.name, '') || ' ' || coalesce(g.title, '')) ~ '(borda|crust|tamanho|size)')
        and (not exists (select 1 from public.addon_group_categories gc where gc.group_id = g.id)
          or exists (select 1 from public.addon_group_categories gc where gc.group_id = g.id and gc.category_id = p.category_id))
    ), '{}'::uuid[]) else '{}'::uuid[] end;

create or replace function public.save_product_with_prices(p_store_id uuid,p_product_id uuid,p_product jsonb,p_prices jsonb)
returns public.products language plpgsql security invoker set search_path='' as $$
declare
  saved public.products;
  entry jsonb;
  pid uuid:=coalesce(p_product_id,gen_random_uuid());
  amount numeric;
  fixed_amount numeric;
  max_flavors_value smallint;
  existing_max_flavors smallint;
  catalog_max_flavors smallint;
  size_id_value uuid;
  category_id_value uuid;
  is_pizza_value boolean;
  has_crusts_value boolean;
  has_extras_value boolean;
  allowed_flavors uuid[];
  allowed_crusts uuid[];
  allowed_extras uuid[];
  frac_mode text:=coalesce(nullif(p_product->>'fraction_pricing_mode',''),'max');
  frac_fixed numeric:=null;
begin
 if auth.uid() is null or not private.member_store(p_store_id) then
   raise exception 'Loja não autorizada' using errcode='42501';
 end if;
 if jsonb_typeof(p_product) is distinct from 'object' or jsonb_typeof(p_prices) is distinct from 'array' then
   raise exception 'Cadastro inválido' using errcode='22023';
 end if;
 if jsonb_array_length(p_prices)>100 then raise exception 'Quantidade de tamanhos inválida'; end if;
 if frac_mode in ('proportional','proporcional') then frac_mode:='average'; end if;
 if frac_mode not in ('max','average','fixed') then frac_mode:='max'; end if;
 category_id_value:=(p_product->>'category_id')::uuid;
 is_pizza_value:=coalesce((p_product->>'is_pizza')::boolean,false);
 has_crusts_value:=coalesce((p_product->>'has_crusts')::boolean,false);
 has_extras_value:=coalesce((p_product->>'has_extras')::boolean,false);

 if p_product ? 'fraction_fixed_price' and (p_product->>'fraction_fixed_price') is not null and (p_product->>'fraction_fixed_price') <> 'null' and (p_product->>'fraction_fixed_price') <> '' then
   frac_fixed:=(p_product->>'fraction_fixed_price')::numeric;
   if frac_fixed is not null and (frac_fixed<=0 or frac_fixed>99999999.99 or frac_fixed<>round(frac_fixed,2)) then
     raise exception 'Valor fixo da dividida inválido' using errcode='22023';
   end if;
 else
   frac_fixed:=null;
 end if;
 if frac_mode<>'fixed' then frac_fixed:=null; end if;

 if p_product_id is not null then
   select * into saved from public.products where id=pid and store_id=p_store_id for update;
   if not found then raise exception 'Produto não autorizado' using errcode='42501'; end if;
 end if;

 -- Um cliente antigo que não envia os novos campos mantém as escolhas atuais.
 if p_product ? 'allowed_flavor_ids' then
   if jsonb_typeof(p_product->'allowed_flavor_ids') is distinct from 'array' or jsonb_array_length(p_product->'allowed_flavor_ids')>200 then raise exception 'Sabores permitidos inválidos' using errcode='22023'; end if;
   select coalesce(array_agg(distinct value::uuid order by value::uuid), '{}'::uuid[]) into allowed_flavors from jsonb_array_elements_text(p_product->'allowed_flavor_ids') as x(value);
 elsif p_product_id is not null then allowed_flavors:=saved.allowed_flavor_ids;
 elsif is_pizza_value then
   select coalesce(array_agg(q.id order by q.display_order, q.id), '{}'::uuid[]) into allowed_flavors from public.products q where q.store_id=p_store_id and q.is_pizza and q.id<>pid;
 else allowed_flavors:='{}'::uuid[];
 end if;

 if p_product ? 'allowed_crust_option_ids' then
   if jsonb_typeof(p_product->'allowed_crust_option_ids') is distinct from 'array' or jsonb_array_length(p_product->'allowed_crust_option_ids')>200 then raise exception 'Bordas permitidas inválidas' using errcode='22023'; end if;
   select coalesce(array_agg(distinct value::uuid order by value::uuid), '{}'::uuid[]) into allowed_crusts from jsonb_array_elements_text(p_product->'allowed_crust_option_ids') as x(value);
 elsif p_product_id is not null then allowed_crusts:=saved.allowed_crust_option_ids;
 elsif has_crusts_value then
   select coalesce(array_agg(o.id order by o.display_order, o.id), '{}'::uuid[]) into allowed_crusts
   from public.addon_options o join public.addon_groups g on g.id=o.group_id and g.store_id=p_store_id
   where lower(coalesce(g.name,'')||' '||coalesce(g.title,'')) ~ '(borda|crust)'
     and (not exists(select 1 from public.addon_group_categories gc where gc.group_id=g.id) or exists(select 1 from public.addon_group_categories gc where gc.group_id=g.id and gc.category_id=category_id_value));
 else allowed_crusts:='{}'::uuid[];
 end if;

 if p_product ? 'allowed_extra_option_ids' then
   if jsonb_typeof(p_product->'allowed_extra_option_ids') is distinct from 'array' or jsonb_array_length(p_product->'allowed_extra_option_ids')>200 then raise exception 'Adicionais permitidos inválidos' using errcode='22023'; end if;
   select coalesce(array_agg(distinct value::uuid order by value::uuid), '{}'::uuid[]) into allowed_extras from jsonb_array_elements_text(p_product->'allowed_extra_option_ids') as x(value);
 elsif p_product_id is not null then allowed_extras:=saved.allowed_extra_option_ids;
 elsif has_extras_value then
   select coalesce(array_agg(o.id order by o.display_order, o.id), '{}'::uuid[]) into allowed_extras
   from public.addon_options o join public.addon_groups g on g.id=o.group_id and g.store_id=p_store_id
   where lower(coalesce(g.name,'')||' '||coalesce(g.title,'')) ~ '(extra|adicional|acompanha|molho)'
     and not (lower(coalesce(g.name,'')||' '||coalesce(g.title,'')) ~ '(borda|crust|tamanho|size)')
     and (not exists(select 1 from public.addon_group_categories gc where gc.group_id=g.id) or exists(select 1 from public.addon_group_categories gc where gc.group_id=g.id and gc.category_id=category_id_value));
 else allowed_extras:='{}'::uuid[];
 end if;

 if not is_pizza_value and cardinality(allowed_flavors)>0 then raise exception 'Produto comum não pode dividir sabores' using errcode='22023'; end if;
 if exists(select 1 from unnest(allowed_flavors) as x(id) left join public.products q on q.id=x.id where q.id is null or q.store_id<>p_store_id or not q.is_pizza or q.id=pid) then raise exception 'Sabor permitido não pertence à loja' using errcode='22023'; end if;
 if exists(select 1 from unnest(allowed_crusts) as x(id) left join public.addon_options o on o.id=x.id left join public.addon_groups g on g.id=o.group_id where g.id is null or g.store_id<>p_store_id or lower(coalesce(g.name,'')||' '||coalesce(g.title,'')) !~ '(borda|crust)' or (exists(select 1 from public.addon_group_categories gc where gc.group_id=g.id) and not exists(select 1 from public.addon_group_categories gc where gc.group_id=g.id and gc.category_id=category_id_value))) then raise exception 'Borda permitida não pertence à categoria do produto' using errcode='22023'; end if;
 if exists(select 1 from unnest(allowed_extras) as x(id) left join public.addon_options o on o.id=x.id left join public.addon_groups g on g.id=o.group_id where g.id is null or g.store_id<>p_store_id or lower(coalesce(g.name,'')||' '||coalesce(g.title,'')) !~ '(extra|adicional|acompanha|molho)' or lower(coalesce(g.name,'')||' '||coalesce(g.title,'')) ~ '(borda|crust|tamanho|size)' or (exists(select 1 from public.addon_group_categories gc where gc.group_id=g.id) and not exists(select 1 from public.addon_group_categories gc where gc.group_id=g.id and gc.category_id=category_id_value))) then raise exception 'Adicional permitido não pertence à categoria do produto' using errcode='22023'; end if;

 has_crusts_value:=cardinality(allowed_crusts)>0;
 has_extras_value:=cardinality(allowed_extras)>0;
 if p_product_id is not null then
   update public.products set name=p_product->>'name',category_id=category_id_value,
    description=p_product->>'description',image_url=p_product->>'image_url',codigo=(p_product->>'codigo')::integer,
    is_pizza=is_pizza_value,available=(p_product->>'available')::boolean,
    has_crusts=has_crusts_value,has_extras=has_extras_value,
    allowed_flavor_ids=allowed_flavors,allowed_crust_option_ids=allowed_crusts,allowed_extra_option_ids=allowed_extras,
    is_featured=(p_product->>'is_featured')::boolean,featured_order=(p_product->>'featured_order')::integer,
    fraction_pricing_mode=frac_mode,fraction_fixed_price=frac_fixed,
    base_price=case when is_pizza_value then 0 else (p_product->>'base_price')::numeric end
   where id=pid and store_id=p_store_id returning * into saved;
 else
   insert into public.products(id,store_id,name,category_id,description,image_url,codigo,is_pizza,available,has_crusts,has_extras,allowed_flavor_ids,allowed_crust_option_ids,allowed_extra_option_ids,is_featured,featured_order,fraction_pricing_mode,fraction_fixed_price,base_price)
   values(pid,p_store_id,p_product->>'name',category_id_value,p_product->>'description',p_product->>'image_url',
    (p_product->>'codigo')::integer,is_pizza_value,(p_product->>'available')::boolean,has_crusts_value,has_extras_value,
    allowed_flavors,allowed_crusts,allowed_extras,(p_product->>'is_featured')::boolean,
    (p_product->>'featured_order')::integer,frac_mode,frac_fixed,case when is_pizza_value then 0 else (p_product->>'base_price')::numeric end)
   returning * into saved;
 end if;

 if not saved.is_pizza and jsonb_array_length(p_prices)>0 then raise exception 'Produto comum não recebe preços de pizza'; end if;
 if (select count(*)<>count(distinct e->>'size_id') from jsonb_array_elements(p_prices) e) then raise exception 'Tamanho repetido'; end if;
 for entry in select * from jsonb_array_elements(p_prices) loop
   if jsonb_typeof(entry->'price') is distinct from 'number' then raise exception 'Preço deve ser numérico'; end if;
   amount:=(entry->>'price')::numeric;
   if amount<=0 or amount>99999999.99 or amount<>round(amount,2) then raise exception 'Preço inválido'; end if;
   size_id_value:=(entry->>'size_id')::uuid;
   select max_flavors into catalog_max_flavors from public.pizza_sizes where id=size_id_value and store_id=p_store_id;
   if catalog_max_flavors is null then raise exception 'Tamanho não pertence à loja' using errcode='22023'; end if;
   select max_flavors into existing_max_flavors from public.product_size_prices where product_id=pid and size_id=size_id_value;
   if entry ? 'max_flavors' then
     if jsonb_typeof(entry->'max_flavors') is distinct from 'number' or (entry->>'max_flavors')::integer not between 1 and 4 or (entry->>'max_flavors')::numeric<>(entry->>'max_flavors')::integer then raise exception 'Limite de sabores inválido' using errcode='22023'; end if;
     max_flavors_value:=(entry->>'max_flavors')::smallint;
   else max_flavors_value:=coalesce(existing_max_flavors,catalog_max_flavors,1)::smallint;
   end if;
   fixed_amount:=null;
   if entry ? 'fraction_fixed_price' and (entry->>'fraction_fixed_price') is not null and (entry->>'fraction_fixed_price') <> 'null' and (entry->>'fraction_fixed_price') <> '' then
     if jsonb_typeof(entry->'fraction_fixed_price') is distinct from 'number' then raise exception 'Valor fixo da dividida deve ser numérico'; end if;
     fixed_amount:=(entry->>'fraction_fixed_price')::numeric;
     if fixed_amount is not null and (fixed_amount<=0 or fixed_amount>99999999.99 or fixed_amount<>round(fixed_amount,2)) then raise exception 'Valor fixo da dividida inválido'; end if;
   end if;
   if frac_mode='fixed' and saved.is_pizza and fixed_amount is null then raise exception 'Informe o valor fixo da dividida para cada tamanho com preço' using errcode='22023'; end if;
   if frac_mode<>'fixed' then fixed_amount:=null; end if;
   insert into public.product_size_prices(product_id,size_id,price,fraction_fixed_price,max_flavors)
   values(pid,size_id_value,amount,fixed_amount,max_flavors_value)
   on conflict (product_id,size_id) do update set price=excluded.price,fraction_fixed_price=excluded.fraction_fixed_price,max_flavors=excluded.max_flavors;
 end loop;
 delete from public.product_size_prices pp where pp.product_id=pid and not exists(select 1 from jsonb_array_elements(p_prices) e where (e->>'size_id')::uuid=pp.size_id);
 if saved.is_pizza then
   update public.products set base_price=coalesce((select min(price) from public.product_size_prices where product_id=pid),0) where id=pid returning * into saved;
 end if;
 if saved.is_pizza and saved.available and not exists(
   select 1 from public.product_size_prices v join public.pizza_sizes s on s.id=v.size_id
   where v.product_id=pid and s.store_id=p_store_id and s.is_active and v.price>0 and v.price::text not in ('NaN','Infinity','-Infinity')
 ) then raise exception 'Pizza disponível precisa de pelo menos um tamanho ativo com preço válido' using errcode='23514'; end if;
 return saved;
end $$;
revoke all on function public.save_product_with_prices(uuid,uuid,jsonb,jsonb) from public,anon;
grant execute on function public.save_product_with_prices(uuid,uuid,jsonb,jsonb) to authenticated;

commit;
