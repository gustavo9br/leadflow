-- LeadFlow · esquema do banco "leads" (PostgreSQL 17).
-- Aplicado uma vez pelo workflow "[Setup] Schema do banco leads" com a credencial LEADS_ADMIN
-- (dono do banco). Os workflows de produção usam LEADS_APP, que só recebe SELECT/INSERT/UPDATE
-- por ALTER DEFAULT PRIVILEGES: não existe DELETE, então a trilha de auditoria não pode ser apagada.
-- Idempotente: pode ser reaplicado sem perder dados.

CREATE SEQUENCE IF NOT EXISTS leads_protocolo_seq;

-- Time comercial que recebe os leads encaminhados.
CREATE TABLE IF NOT EXISTS vendedores (
  id              integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  nome            text NOT NULL,
  email           text NOT NULL UNIQUE,
  telegram_chat_id text,                       -- vazio = usa o chat padrão do ambiente
  equipe          text NOT NULL CHECK (equipe IN ('contas_estrategicas','regional','inside_sales')),
  ufs             text[] NOT NULL DEFAULT '{}', -- UFs atendidas (equipe regional)
  ativo           boolean NOT NULL DEFAULT true,
  criado_em       timestamptz NOT NULL DEFAULT now()
);

-- Um registro por solicitação recebida, em qualquer canal.
CREATE TABLE IF NOT EXISTS leads (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  protocolo       text NOT NULL UNIQUE DEFAULT ('LD-' || to_char(now() AT TIME ZONE 'America/Sao_Paulo','YYMMDD') || '-' || lpad(nextval('leads_protocolo_seq')::text, 5, '0')),
  canal           text NOT NULL CHECK (canal IN ('formulario','webhook','email')),
  status          text NOT NULL DEFAULT 'recebido' CHECK (status IN
                    ('recebido','aguardando_enriquecimento','qualificado','encaminhado','nutricao','bloqueado','descartado','duplicado')),
  -- contato (normalizado a partir de qualquer canal)
  nome            text,
  email           text NOT NULL,
  telefone        text,
  empresa         text,
  cnpj            text,
  cep             text,
  mensagem        text,
  dedupe_key      text NOT NULL,               -- md5(email|cnpj|mensagem), janela de 24 h
  duplicado_de    bigint REFERENCES leads(id),
  -- enriquecimento (BrasilAPI / ViaCEP)
  enriq_status    text NOT NULL DEFAULT 'pendente' CHECK (enriq_status IN ('pendente','ok','parcial','falhou','nao_aplicavel')),
  enriq_tentativas integer NOT NULL DEFAULT 0,
  enriq_proxima_em timestamptz,
  enriq_erro      text,
  razao_social    text,
  nome_fantasia   text,
  cnae            text,
  cnae_descricao  text,
  porte           text,
  situacao_cadastral text,
  capital_social  numeric(16,2),
  uf              char(2),
  cidade          text,
  regiao          text,
  -- qualificação pela IA
  ia_intencao     text,
  ia_score        integer CHECK (ia_score BETWEEN 0 AND 100),
  ia_classificacao text,
  ia_urgencia     text,
  ia_produto      text,
  ia_confianca    numeric(3,2),
  ia_resumo       text,
  ia_resposta     text,
  ia_modelo       text,
  -- roteamento
  vendedor_id     integer REFERENCES vendedores(id),
  regra_roteamento text,
  sla_ate         timestamptz,
  contatado_em    timestamptz,
  dados_brutos    jsonb,                       -- payload recebido, sem cabeçalhos nem chaves
  criado_em       timestamptz NOT NULL DEFAULT now(),
  atualizado_em   timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS leads_dedupe_idx    ON leads (dedupe_key, criado_em DESC);
CREATE INDEX IF NOT EXISTS leads_status_idx    ON leads (status);
CREATE INDEX IF NOT EXISTS leads_pendentes_idx ON leads (enriq_proxima_em) WHERE status = 'aguardando_enriquecimento';
CREATE INDEX IF NOT EXISTS leads_email_idx     ON leads (lower(email));

-- Trilha de auditoria: cada passo relevante do processo vira uma linha (somente inserção).
CREATE TABLE IF NOT EXISTS eventos (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  lead_id     bigint REFERENCES leads(id),
  tipo        text NOT NULL,
  ator        text NOT NULL,                   -- sistema | ia | brasilapi | viacep | vendedor
  detalhe     jsonb NOT NULL DEFAULT '{}'::jsonb,
  execucao_id text,
  criado_em   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS eventos_lead_idx ON eventos (lead_id, criado_em);

-- Falhas e entradas rejeitadas (dead-letter): nada se perde em silêncio.
CREATE TABLE IF NOT EXISTS falhas (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tipo        text NOT NULL CHECK (tipo IN ('validacao','api','execucao')),
  workflow    text,
  no          text,
  mensagem    text,
  payload     jsonb,
  lead_id     bigint,
  execucao_id text,
  criado_em   timestamptz NOT NULL DEFAULT now()
);

-- Tag nomeada ($fn$) porque o nó Postgres do n8n transforma "$$" em "$" ao montar a consulta.
CREATE OR REPLACE FUNCTION set_atualizado_em() RETURNS trigger LANGUAGE plpgsql AS $fn$
BEGIN
  NEW.atualizado_em := now();
  RETURN NEW;
END $fn$;

DROP TRIGGER IF EXISTS leads_atualizado_em ON leads;
CREATE TRIGGER leads_atualizado_em BEFORE UPDATE ON leads FOR EACH ROW EXECUTE FUNCTION set_atualizado_em();

-- Carga atual de cada vendedor (usada no roteamento: menor carga primeiro).
CREATE OR REPLACE VIEW v_carga_vendedores AS
SELECT v.id, v.nome, v.email, v.telegram_chat_id, v.equipe, v.ufs, v.ativo,
       count(l.id) FILTER (WHERE l.status = 'encaminhado' AND l.contatado_em IS NULL) AS leads_abertos
FROM vendedores v
LEFT JOIN leads l ON l.vendedor_id = v.id
GROUP BY v.id;

-- Indicadores para o painel e para o vídeo.
CREATE OR REPLACE VIEW v_kpis AS
SELECT
  count(*) FILTER (WHERE status <> 'duplicado')                       AS leads_total,
  count(*) FILTER (WHERE status = 'encaminhado')                      AS encaminhados,
  count(*) FILTER (WHERE status = 'nutricao')                         AS nutricao,
  count(*) FILTER (WHERE status IN ('bloqueado','descartado'))        AS descartados,
  count(*) FILTER (WHERE status = 'duplicado')                        AS duplicados,
  count(*) FILTER (WHERE status = 'aguardando_enriquecimento')        AS aguardando_enriquecimento,
  count(*) FILTER (WHERE enriq_status = 'ok')                         AS enriquecidos,
  round(avg(ia_score), 1)                                             AS score_medio,
  round((avg(extract(epoch FROM (contatado_em - criado_em)) / 60) FILTER (WHERE contatado_em IS NOT NULL))::numeric, 1) AS min_ate_contato
FROM leads;

-- Time comercial de exemplo (fictício). Sem telegram_chat_id: o aviso vai para o chat padrão do ambiente.
INSERT INTO vendedores (nome, email, equipe, ufs) VALUES
  ('Helena Duarte',   'helena.duarte@aurora.example',   'contas_estrategicas', '{}'),
  ('Rafael Moreira',  'rafael.moreira@aurora.example',  'regional', '{SP,RJ,MG,ES}'),
  ('Camila Teixeira', 'camila.teixeira@aurora.example', 'regional', '{PR,SC,RS}'),
  ('Bruno Almeida',   'bruno.almeida@aurora.example',   'regional', '{BA,SE,AL,PE,PB,RN,CE,PI,MA}'),
  ('Larissa Nunes',   'larissa.nunes@aurora.example',   'regional', '{DF,GO,MT,MS,AM,PA,AC,RO,RR,AP,TO}'),
  ('Diego Ferraz',    'diego.ferraz@aurora.example',    'inside_sales', '{}')
ON CONFLICT (email) DO NOTHING;
