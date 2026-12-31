-- Atualização diária da base da XBZ (tabelas produtos_xbz e precos_xbz).
-- Conferido com o manual XBZ API V.002 (limite: 24 acessos por dia).
-- Executar uma vez no Supabase. Depois, ligar com o CNPJ (só números) e o token da XBZ:
--   select xbz.ligar('CNPJ', 'TOKEN');
-- ATENÇÃO: este repositório é público. Nunca salvar aqui o CNPJ ou o token reais.
--
-- O banco pede a lista completa à API de clientes da XBZ todo dia às 6h20 (Brasília)
-- e grava preço, estoque e foto. Nada é apagado: produto que saiu da lista fica
-- "INDISPONÍVEL" com estoque 0. Produtos novos entram com status 'catalogo', que o
-- botão "Sincronizar XBZ" ignora de propósito: importar milhares de produtos
-- estouraria o localStorage do app.

begin;

create extension if not exists pg_net;
create extension if not exists pg_cron;
create extension if not exists supabase_vault;

create schema if not exists xbz;
revoke all on schema xbz from public, anon, authenticated;

-- Cópia da base como estava antes da primeira atualização
create table if not exists xbz.copia_produtos as select * from public.produtos_xbz;
create table if not exists xbz.copia_precos   as select * from public.precos_xbz;

-- 'catalogo' = produto da lista completa, fora do botão "Sincronizar XBZ"
alter table public.produtos_xbz drop constraint if exists produtos_xbz_status_check;
alter table public.produtos_xbz add constraint produtos_xbz_status_check
  check (status in ('rascunho', 'validado', 'inativo', 'catalogo'));

alter table public.precos_xbz
  add column if not exists estoque integer,
  add column if not exists imagem_url text,
  add column if not exists reposicao text,
  add column if not exists ncm text,
  add column if not exists peso numeric,
  add column if not exists altura numeric,
  add column if not exists largura numeric,
  add column if not exists profundidade numeric;

create table if not exists xbz.atualizacoes (
  id bigint generated always as identity primary key,
  pedido bigint not null,
  pedido_em timestamptz not null default now(),
  terminou_em timestamptz,
  situacao text not null default 'aguardando',
  itens integer,
  detalhe text
);

alter table xbz.copia_produtos enable row level security;
alter table xbz.copia_precos   enable row level security;
alter table xbz.atualizacoes   enable row level security;

create or replace function xbz.numero(t text) returns numeric
language sql immutable set search_path = '' as $$
  select case
    when t ~ '^\s*-?\d+(\.\d+)?\s*$' then trim(t)::numeric
    when t ~ '^\s*-?[\d.]*\d,\d+\s*$' then replace(replace(trim(t), '.', ''), ',', '.')::numeric
  end
$$;

-- Passo 1: pede a lista (a resposta chega sozinha alguns instantes depois)
create or replace function xbz.pedir() returns bigint
language plpgsql security definer set search_path = '' as $$
declare v_pedido bigint; v_cnpj text; v_token text;
begin
  select decrypted_secret into v_cnpj  from vault.decrypted_secrets where name = 'xbz_cnpj';
  select decrypted_secret into v_token from vault.decrypted_secrets where name = 'xbz_token';
  if v_cnpj is null or v_token is null then
    raise exception 'Falta guardar o CNPJ e o token da XBZ: use xbz.ligar.';
  end if;
  v_pedido := net.http_get(
    url := 'https://api.minhaxbz.com.br:5001/api/clientes/GetListaDeProdutos',
    params := jsonb_build_object('cnpj', v_cnpj, 'token', v_token),
    timeout_milliseconds := 600000);
  insert into xbz.atualizacoes (pedido) values (v_pedido);
  return v_pedido;
end $$;

-- Chamada de hora em hora, das 6h20 às 12h20: só pede se a lista do dia ainda não entrou
create or replace function xbz.tentar() returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not exists (select 1 from xbz.atualizacoes
                 where situacao = 'aguardando'
                    or (situacao = 'ok' and pedido_em >= date_trunc('day', now() at time zone 'UTC') at time zone 'UTC' + interval '8 hours')) then
    perform xbz.pedir();
  end if;
end $$;

-- Guarda as credenciais no cofre do Supabase, agenda e já pede a primeira lista.
-- Também serve para trocar o token depois.
create or replace function xbz.ligar(p_cnpj text, p_token text) returns text
language plpgsql security definer set search_path = '' as $$
declare v_id uuid; r record;
begin
  if p_token is null or trim(p_token) = '' or p_token like 'COLE%' then
    raise exception 'Troque COLE_AQUI_O_TOKEN pelo código de acesso da XBZ.';
  end if;
  for r in select * from (values ('xbz_cnpj', regexp_replace(p_cnpj, '\D', '', 'g')), ('xbz_token', trim(p_token))) t(nome, valor) loop
    select id into v_id from vault.secrets where name = r.nome;
    if v_id is null then perform vault.create_secret(r.valor, r.nome);
    else perform vault.update_secret(v_id, r.valor); end if;
  end loop;
  -- 6h20 às 12h20 em Brasília: na hora cheia a XBZ devolve a lista pela metade. A gravação confere a cada 5 minutos se há resposta pendente.
  perform cron.schedule('xbz-pedir', '20 9-15 * * *', 'select xbz.tentar()');
  perform cron.schedule('xbz-gravar', '*/5 * * * *', 'select xbz.gravar()');
  perform xbz.pedir();
  return 'Tudo certo! A base fica pronta em até 10 minutos.';
end $$;

-- Mínimo para tratar a lista como completa: 90% da última lista completa
create or replace function xbz.minimo() returns integer
language sql stable security definer set search_path = '' as $$
  select coalesce((select ceil(itens * 0.9)::integer from xbz.atualizacoes where situacao = 'ok' order by id desc limit 1), 500)
$$;

-- Passo 2: grava a lista recebida
create or replace function xbz.aplicar(p_lista jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare v_itens integer;
begin
  if jsonb_typeof(p_lista) is distinct from 'array' then
    raise exception 'A XBZ não devolveu uma lista de produtos.';
  end if;

  drop table if exists pg_temp.xbz_nova;
  create temp table xbz_nova on commit drop as
  select distinct on (variante) *
  from (
    select upper(trim(i->>'CodigoComposto')) as variante,
           split_part(upper(trim(i->>'CodigoComposto')), '-', 1) as modelo,
           nullif(trim(i->>'CodigoXbz'), '') as sku,
           nullif(trim(i->>'Nome'), '') as nome,
           nullif(trim(i->>'Descricao'), '') as descricao,
           -- WebTipo também traz a etiqueta de saldo, que não é categoria
           case when trim(i->>'WebTipo') not in ('', 'PONTA DE ESTOQUE') then trim(i->>'WebTipo') end as categoria,
           nullif(trim(i->>'ImageLink'), '') as imagem,
           nullif(trim(i->>'SiteLink'), '') as link,
           -- 0001-01-01 = sem data prevista
           case when i->>'ReposicaoDataPrevista' !~ '^0001' then nullif(left(trim(i->>'ReposicaoDataPrevista'), 10), '') end as reposicao,
           nullif(trim(i->>'Ncm'), '') as ncm,
           xbz.numero(i->>'Peso') as peso, xbz.numero(i->>'Altura') as altura,
           xbz.numero(i->>'Largura') as largura, xbz.numero(i->>'Profundidade') as profundidade,
           coalesce(xbz.numero(i->>'PrecoVenda'), 0) as preco,
           greatest(coalesce(xbz.numero(i->>'QuantidadeDisponivel'), 0), 0)::integer as estoque
    from jsonb_array_elements(p_lista) i
  ) x
  where variante <> '' and nome is not null
  order by variante, estoque desc;

  select count(*) into v_itens from pg_temp.xbz_nova;
  -- Lista cortada ou com formato diferente não pode zerar a base
  if v_itens < 500 then
    raise exception 'Lista incompleta: % itens. A base não foi alterada.', v_itens;
  end if;
  if (select count(*) from pg_temp.xbz_nova where preco > 0) < v_itens / 2
     or not exists (select 1 from pg_temp.xbz_nova where estoque > 0) then
    raise exception 'A lista veio sem preços ou sem estoque. A base não foi alterada.';
  end if;

  -- Alguns modelos já gravados têm código diferente do prefixo (13780N-AMA fica em 13780)
  update pg_temp.xbz_nova n set modelo = m.codigo_xbz
  from (select distinct on (split_part(codigo_variante, '-', 1)) split_part(codigo_variante, '-', 1) as prefixo, codigo_xbz
        from public.precos_xbz order by 1, id) m
  where m.prefixo = n.modelo;

  update public.precos_xbz p set
    sku = coalesce(n.sku, p.sku), preco = n.preco, estoque = n.estoque,
    preco_texto = 'R$ ' || translate(to_char(n.preco, 'FM999,990.00'), ',.', '.,'),
    disponivel = case when n.preco <= 0 then 'CONSULTE' when n.estoque > 0 then 'SIM' else 'INDISPONÍVEL' end,
    imagem_url = coalesce(n.imagem, p.imagem_url), reposicao = n.reposicao,
    ncm = n.ncm, peso = n.peso, altura = n.altura, largura = n.largura, profundidade = n.profundidade, atualizado_em = now()
  from pg_temp.xbz_nova n where n.variante = p.codigo_variante;

  insert into public.precos_xbz (codigo_xbz, codigo_variante, sku, preco, preco_texto, disponivel, estoque, imagem_url, reposicao, ncm, peso, altura, largura, profundidade, atualizado_em)
  select n.modelo, n.variante, n.sku, n.preco,
         'R$ ' || translate(to_char(n.preco, 'FM999,990.00'), ',.', '.,'),
         case when n.preco <= 0 then 'CONSULTE' when n.estoque > 0 then 'SIM' else 'INDISPONÍVEL' end,
         n.estoque, n.imagem, n.reposicao, n.ncm, n.peso, n.altura, n.largura, n.profundidade, now()
  from pg_temp.xbz_nova n
  where not exists (select 1 from public.precos_xbz p where p.codigo_variante = n.variante);

  update public.precos_xbz p set disponivel = 'INDISPONÍVEL', estoque = 0, atualizado_em = now()
  where v_itens >= xbz.minimo() -- lista parcial atualiza o que veio, mas não zera o que faltou
    and not exists (select 1 from pg_temp.xbz_nova n where n.variante = p.codigo_variante);

  -- Um registro por modelo, a partir da cor com mais estoque
  update public.produtos_xbz p set
    nome = m.nome, descricao = coalesce(m.descricao, p.descricao), categoria = coalesce(m.categoria, p.categoria),
    imagem_url = coalesce(m.imagem, p.imagem_url), link_fornecedor = coalesce(p.link_fornecedor, m.link), atualizado_em = now()
  from (select distinct on (modelo) * from pg_temp.xbz_nova order by modelo, estoque desc, variante) m
  where m.modelo = p.codigo_xbz;

  insert into public.produtos_xbz (codigo_xbz, nome, sku, categoria, descricao, imagem_url, link_fornecedor, status, origem, atualizado_em)
  select m.modelo, m.nome, m.sku, m.categoria, m.descricao, m.imagem, m.link, 'catalogo', 'xbz', now()
  from (select distinct on (modelo) * from pg_temp.xbz_nova order by modelo, estoque desc, variante) m
  where not exists (select 1 from public.produtos_xbz p where p.codigo_xbz = m.modelo);

  return v_itens;
end $$;

create or replace function xbz.gravar() returns void
language plpgsql security definer set search_path = '' as $$
declare a record; r record; v_itens integer;
begin
  for a in select * from xbz.atualizacoes where situacao = 'aguardando' order by id loop
    select * into r from net._http_response where id = a.pedido;
    if not found then
      if a.pedido_em < now() - interval '20 minutes' then
        update xbz.atualizacoes set situacao = 'erro', terminou_em = now(), detalhe = 'A XBZ não respondeu.' where id = a.id;
      end if;
      continue;
    end if;
    begin
      if r.status_code is distinct from 200 then
        raise exception 'A XBZ respondeu %: %', coalesce(r.status_code::text, 'sem código'), left(coalesce(r.error_msg, r.content, ''), 200);
      end if;
      v_itens := xbz.aplicar(r.content::jsonb);
      update xbz.atualizacoes set terminou_em = now(), itens = v_itens,
        situacao = case when v_itens >= xbz.minimo() then 'ok' else 'parcial' end,
        detalhe = case when v_itens < xbz.minimo() then 'A XBZ mandou só parte da lista. O que faltou ficou como estava.' end
      where id = a.id;
    exception when others then
      update xbz.atualizacoes set situacao = 'erro', terminou_em = now(), detalhe = left(sqlerrm, 300) where id = a.id;
    end;
  end loop;
end $$;

revoke all on all functions in schema xbz from public, anon, authenticated;
revoke all on all tables in schema xbz from public, anon, authenticated;

commit;

-- Para conferir depois:  select * from xbz.atualizacoes order by id desc limit 5;
