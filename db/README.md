# Banco de dados do LeadFlow

PostgreSQL 17. Um banco `leads` e dois papéis com responsabilidades diferentes:

| Papel | Uso | Privilégios |
|---|---|---|
| `leads_admin` | dono do banco; só aplica `schema.sql` | tudo no banco `leads` |
| `leads_app` | credencial dos workflows (`LEADS_APP`) | `SELECT`, `INSERT`, `UPDATE`; **sem `DELETE`** |

## Criação (no console do container do Postgres, como superusuário)

Troque `SENHA_ADMIN` e `SENHA_APP` por senhas aleatórias (`openssl rand -hex 16`).

```sh
psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 \
  -c "CREATE ROLE leads_admin LOGIN PASSWORD 'SENHA_ADMIN'" \
  -c "CREATE ROLE leads_app LOGIN PASSWORD 'SENHA_APP'" \
  -c "CREATE DATABASE leads OWNER leads_admin" \
  -c "REVOKE ALL ON DATABASE leads FROM PUBLIC" \
  -c "GRANT CONNECT ON DATABASE leads TO leads_app"

psql -U "$POSTGRES_USER" -d leads -v ON_ERROR_STOP=1 \
  -c "GRANT USAGE ON SCHEMA public TO leads_app" \
  -c "ALTER DEFAULT PRIVILEGES FOR ROLE leads_admin IN SCHEMA public GRANT SELECT, INSERT, UPDATE ON TABLES TO leads_app" \
  -c "ALTER DEFAULT PRIVILEGES FOR ROLE leads_admin IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO leads_app"
```

Depois crie no n8n duas credenciais *Postgres* (host `db`, porta `5432`, banco `leads`, SSL desligado): `LEADS_ADMIN` e `LEADS_APP`, e aplique `schema.sql` com `psql -U leads_admin -d leads -f schema.sql` (idempotente; pode rodar de novo sem perder dados).

## Observações

- O `schema.sql` é idempotente e usa `$fn$` em vez de `$$` no corpo da função: o nó Postgres do n8n transforma `$$` em `$` ao montar a consulta.
- Os vendedores do `schema.sql` são fictícios (`@aurora.example`). O aviso de Telegram usa o `telegram_chat_id` do vendedor ou, se estiver vazio, o chat padrão do ambiente.
