"""Read-only data access for the Account Brief agent.

All reads go through one SQL warehouse using ``statement_execution`` with bound parameters.
Credentials are resolved in a single place (``get_client``). Today it returns the app's
service principal client. To add per-user permission trimming later, return
``get_user_workspace_client()`` instead (on-behalf-of auth) and grant the end users
SELECT on the tables; no other code in this module changes.
"""

import os
import re
import time
from functools import lru_cache
from typing import Any

from databricks.sdk import WorkspaceClient
from databricks.sdk.service.sql import StatementParameterListItem, StatementState

_IDENT = re.compile(r"^[\w.\-`]+$")


def _ident(env_name: str, default: str) -> str:
    value = os.getenv(env_name, default)
    if not _IDENT.match(value):
        raise ValueError(f"{env_name} is not a valid table identifier: {value!r}")
    return value


ACCOUNT_VIEW = _ident("ACCOUNT_VIEW", "retail_ingest_stage.bronze_salesforce.v_account_brief")
GUIDE_TABLE = _ident("GUIDE_TABLE", "retail_ingest_stage.bronze_salesforce.coach_corpus")

# "&" is stripped by tokenisation, so "Oil & Gas" and "Oil and Gas" must search alike.
_STOPWORDS = {"and", "the", "of"}
MAX_MATCHES = 10
_QUERY_TIMEOUT_S = 180
_GUIDE_TTL_S = 3600
_guide_cache: tuple[float, dict] | None = None


@lru_cache(maxsize=1)
def _service_principal_client() -> WorkspaceClient:
    return WorkspaceClient()


def get_client() -> WorkspaceClient:
    """Single switch point for authentication. See the module docstring."""
    return _service_principal_client()


def _warehouse_id() -> str:
    wid = os.getenv("DATABRICKS_WAREHOUSE_ID")
    if not wid:
        raise RuntimeError("DATABRICKS_WAREHOUSE_ID is not set")
    return wid


def run_query(sql: str, params: dict[str, str] | None = None) -> list[dict[str, Any]]:
    client = get_client()
    resp = client.statement_execution.execute_statement(
        warehouse_id=_warehouse_id(),
        statement=sql,
        parameters=[StatementParameterListItem(name=k, value=v) for k, v in (params or {}).items()]
        or None,
        wait_timeout="30s",
    )
    deadline = time.monotonic() + _QUERY_TIMEOUT_S
    while resp.status.state in (StatementState.PENDING, StatementState.RUNNING):
        if time.monotonic() > deadline:
            raise TimeoutError("SQL warehouse query timed out")
        time.sleep(2)
        resp = client.statement_execution.get_statement(resp.statement_id)
    if resp.status.state != StatementState.SUCCEEDED:
        message = resp.status.error.message if resp.status.error else resp.status.state
        raise RuntimeError(f"SQL query failed: {message}")
    columns = [c.name for c in resp.manifest.schema.columns]
    rows = (resp.result.data_array if resp.result else None) or []
    return [dict(zip(columns, row)) for row in rows]


def name_tokens(name: str) -> list[str]:
    """Split a user-entered company name into lowercase search tokens."""
    tokens = [t for t in re.findall(r"[a-z0-9]+", name.lower()) if t not in _STOPWORDS]
    return tokens[:6]


def search_accounts(name: str) -> list[dict[str, Any]]:
    tokens = name_tokens(name)
    if not tokens:
        return []
    where = " AND ".join(f"lower(Name) LIKE :t{i}" for i in range(len(tokens)))
    params = {f"t{i}": f"%{tok}%" for i, tok in enumerate(tokens)}
    rows = run_query(
        f"""
        SELECT Id, Name, Type, Industry, BillingCity, BillingState, BillingCountry,
               LastModifiedDate
        FROM {ACCOUNT_VIEW}
        WHERE {where}
        ORDER BY Name
        LIMIT {MAX_MATCHES + 1}
        """,
        params,
    )
    return rows


def get_account(account_id: str) -> dict[str, Any] | None:
    rows = run_query(f"SELECT * FROM {ACCOUNT_VIEW} WHERE Id = :id LIMIT 1", {"id": account_id})
    if not rows:
        return None
    # Drop empty fields so the model sees only what the record actually states.
    return {k: v for k, v in rows[0].items() if v not in (None, "")}


def _guide_order(row: dict[str, Any]) -> int:
    match = re.search(r"-(\d+)$", row["id"])
    return int(match.group(1)) if match else 0


def get_training_guide() -> dict[str, Any]:
    global _guide_cache
    if _guide_cache and time.monotonic() - _guide_cache[0] < _GUIDE_TTL_S:
        return _guide_cache[1]
    rows = run_query(
        f"SELECT id, title, section, version, status, updated_at, content FROM {GUIDE_TABLE}"
    )
    rows.sort(key=_guide_order)
    guide = {
        "document": rows[0]["title"] if rows else None,
        "version": rows[0]["version"] if rows else None,
        "status": rows[0]["status"] if rows else None,
        "updated": (rows[0]["updated_at"] or "")[:10] if rows else None,
        "sections": [{"section": r["section"], "text": r["content"]} for r in rows],
    }
    _guide_cache = (time.monotonic(), guide)
    return guide
