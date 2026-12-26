-- don't (
SELECT data #>> '{a,b}', E'it\'s', 'it''s', "odd(name", '\' FROM t WHERE a = ANY(ARRAY['(', 'x']);
CREATE FUNCTION f() RETURNS text AS $body$ BEGIN RETURN 'it''s ('; END $body$ LANGUAGE plpgsql;
/* it's ( */
