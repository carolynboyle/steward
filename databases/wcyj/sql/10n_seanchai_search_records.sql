-- =============================================================================
-- 10n_seanchai_search_records.sql — Which ledger records a search turned up
-- =============================================================================
--
-- A search (SRCH-nnn) can turn up several ledger records, and one record can
-- be found by several searches (re-running with different terms, or from a
-- different site). This adds the link between them:
--
--   seanchai.search_records
--     search_id   the search (internal id, seanchai.searches.id)
--     record_id   the ledger record (internal id, seanchai.records.id)
--     notes       free text about this hit, e.g. 'best match'
--
-- The link carries only a note. Everything else shown in the Records tab
-- (type, status, year, subject, county) is read from the record itself, so
-- there is one home for each fact.
--
-- Also in this file:
--   - api.list_search_records(search_id)    records for one search, newest link first
--   - api.list_record_searches(record_id)   searches for one record (the reverse view)
--   - api.save_search_record(payload, user_id)   add a link, or change its note
--   - api.delete_search_record(id)          removes the LINK only, never the record
--
-- Additive only: no existing table or function is changed.
--
-- Depends on: 07c_seanchai.sql (records, searches), 10m (current searches shape)
-- =============================================================================


-- -----------------------------------------------------------------------------
-- seanchai.search_records
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS seanchai.search_records (
    id         BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    search_id  BIGINT      NOT NULL REFERENCES seanchai.searches (id) ON DELETE CASCADE,
    record_id  BIGINT      NOT NULL REFERENCES seanchai.records  (id) ON DELETE CASCADE,
    notes      TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    created_by BIGINT      REFERENCES identity.app_user (id) ON DELETE SET NULL,
    updated_by BIGINT      REFERENCES identity.app_user (id) ON DELETE SET NULL,
    CONSTRAINT uq_search_records UNIQUE (search_id, record_id)
);

CREATE INDEX IF NOT EXISTS idx_search_records_search ON seanchai.search_records (search_id);
CREATE INDEX IF NOT EXISTS idx_search_records_record ON seanchai.search_records (record_id);

DROP TRIGGER IF EXISTS trg_search_records_updated_at ON seanchai.search_records;
CREATE TRIGGER trg_search_records_updated_at
    BEFORE UPDATE ON seanchai.search_records
    FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_search_records_audit ON seanchai.search_records;
CREATE TRIGGER trg_search_records_audit
    AFTER INSERT OR UPDATE OR DELETE ON seanchai.search_records
    FOR EACH ROW EXECUTE FUNCTION audit.log_change();


-- -----------------------------------------------------------------------------
-- api.list_search_records(search_id) — the records one search turned up
--
-- Newest link first, so the record you just added is at the top. 'id' is the
-- LINK id (what delete and note-edit act on); 'record_pk' is the record's
-- internal id (what opens the record panel); 'record_id' is the human code
-- (PR-039).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION api.list_search_records(p_search_id BIGINT)
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
AS $$
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'id',          sr.id,
                'search_id',   sr.search_id,
                'record_pk',   r.id,
                'record_id',   r.record_id,
                'type_code',   rt.code,
                'record_type', rt.name,
                'status',      rs.name,
                'year',        r.year,
                'subject',     r.subject,
                'county',      r.county,
                'notes',       sr.notes
            )
            ORDER BY sr.id DESC
        ),
        '[]'::JSONB
    )
    FROM seanchai.search_records sr
    JOIN seanchai.records       r  ON r.id  = sr.record_id
    JOIN seanchai.record_type   rt ON rt.id = r.record_type_id
    JOIN seanchai.record_status rs ON rs.id = r.record_status_id
    WHERE sr.search_id = p_search_id;
$$;


-- -----------------------------------------------------------------------------
-- api.list_record_searches(record_id) — the searches that found one record
--
-- The reverse of the above, for a "Found by searches" list on the record
-- form. record_id here is the record's internal id.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION api.list_record_searches(p_record_id BIGINT)
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
AS $$
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'id',           sr.id,
                'record_pk',    sr.record_id,
                'search_pk',    s.id,
                'search_id',    s.search_id,
                'search_terms', s.search_terms,
                'source',       s.source,
                'searched_at',  s.searched_at,
                'notes',        sr.notes
            )
            ORDER BY sr.id DESC
        ),
        '[]'::JSONB
    )
    FROM seanchai.search_records sr
    JOIN seanchai.searches       s ON s.id = sr.search_id
    WHERE sr.record_id = p_record_id;
$$;


-- -----------------------------------------------------------------------------
-- api.save_search_record(payload, user_id)
--
-- Add (no 'id' in payload): needs 'search_id' and 'record_id', both internal
-- ids. Edit (payload has 'id'): changes the note only — a link is never
-- re-pointed at another search or record; delete it and add a new one.
-- 'notes' present = set or clear, absent = keep.
--
-- Returns {success, data, message}; the data is the link as list_search_records
-- shows it, so the grid can update the row in place.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION api.save_search_record(payload JSONB, user_id BIGINT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
    v_id     BIGINT;
    v_search BIGINT;
BEGIN
    IF payload ? 'id' AND NULLIF(payload->>'id', '') IS NOT NULL THEN
        v_id := (payload->>'id')::BIGINT;
        UPDATE seanchai.search_records SET
            notes      = CASE WHEN payload ? 'notes'
                              THEN NULLIF(TRIM(payload->>'notes'), '') ELSE notes END,
            updated_by = user_id
        WHERE id = v_id
        RETURNING search_id INTO v_search;

        IF NOT FOUND THEN
            RETURN jsonb_build_object(
                'success', false, 'message', 'Search record link not found',
                'data', '{}'::JSONB
            );
        END IF;
    ELSE
        IF NULLIF(payload->>'search_id', '') IS NULL
           OR NULLIF(payload->>'record_id', '') IS NULL THEN
            RETURN jsonb_build_object(
                'success', false, 'message', 'A search and a record are both required',
                'data', '{}'::JSONB
            );
        END IF;

        v_search := (payload->>'search_id')::BIGINT;

        INSERT INTO seanchai.search_records (
            search_id, record_id, notes, created_by, updated_by
        ) VALUES (
            v_search,
            (payload->>'record_id')::BIGINT,
            NULLIF(TRIM(payload->>'notes'), ''),
            user_id, user_id
        )
        RETURNING id INTO v_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'data',    (SELECT e FROM jsonb_array_elements(api.list_search_records(v_search)) e
                    WHERE (e->>'id')::BIGINT = v_id),
        'message', 'OK'
    );

EXCEPTION
    WHEN unique_violation THEN
        RETURN jsonb_build_object(
            'success', false, 'message', 'That record is already linked to this search',
            'data', '{}'::JSONB
        );
    WHEN foreign_key_violation THEN
        RETURN jsonb_build_object(
            'success', false, 'message', 'That search or record does not exist',
            'data', '{}'::JSONB
        );
END;
$$;


-- -----------------------------------------------------------------------------
-- api.delete_search_record(id) — removes the link only (the audit log keeps it)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION api.delete_search_record(p_id BIGINT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
    DELETE FROM seanchai.search_records WHERE id = p_id;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success', false, 'message', 'Search record link not found',
            'data', '{}'::JSONB
        );
    END IF;

    RETURN jsonb_build_object('success', true, 'data', '{}'::JSONB, 'message', 'OK');
END;
$$;


-- =============================================================================
-- GRANTs — re-run after every new api.* function (snapshot, not a policy)
-- =============================================================================

GRANT SELECT, INSERT, UPDATE, DELETE ON seanchai.search_records TO steward;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA seanchai TO steward;

GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA api TO web_app_user;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA api TO steward;
