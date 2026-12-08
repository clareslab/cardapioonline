-- Mamute: aberta todos os dias das 19:00 às 02:00 (madrugada seguinte).
-- Loja: a5f88e35-f150-4c37-a7bd-2220e02ad2c8 (pizzaria-mamute)
-- Rode no SQL Editor do Supabase. O sistema entende close < open como virada de dia.

-- 1) Grade de horários (segunda a domingo, sem pausa de almoço)
update public.store_settings
set schedule = '{
  "seg": {"open": "19:00", "close": "02:00"},
  "ter": {"open": "19:00", "close": "02:00"},
  "qua": {"open": "19:00", "close": "02:00"},
  "qui": {"open": "19:00", "close": "02:00"},
  "sex": {"open": "19:00", "close": "02:00"},
  "sab": {"open": "19:00", "close": "02:00"},
  "dom": {"open": "19:00", "close": "02:00"},
  "hasLunchClosure": false
}'::jsonb,
    updated_at = now()
where store_id = 'a5f88e35-f150-4c37-a7bd-2220e02ad2c8';

-- 2) Loja aberta + texto exibido no cardápio (mesmo formato que o painel gera)
update public.stores
set status = 'open',
    opening_hours = 'Segunda 19:00-02:00, Terça 19:00-02:00, Quarta 19:00-02:00, Quinta 19:00-02:00, Sexta 19:00-02:00, Sábado 19:00-02:00, Domingo 19:00-02:00',
    updated_at = now()
where id = 'a5f88e35-f150-4c37-a7bd-2220e02ad2c8';

-- 3) Conferência (esperado: 1 linha, status open)
select s.slug, s.status, s.opening_hours, st.schedule
from public.stores s
join public.store_settings st on st.store_id = s.id
where s.id = 'a5f88e35-f150-4c37-a7bd-2220e02ad2c8';
