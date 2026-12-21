-- Plumber v1 configuration export. READ ONLY: this file contains no DDL and no
-- DML. It emits one JSON document on stdout that the v1migrate binary reads.
-- Run it as:  psql "$DSN" --no-psqlrc -tAq -v ON_ERROR_STOP=1 -f export.sql > v1-config.json
-- Needs Plumber v1 2.43.0 or later (the release that carries the
-- framework_scope_filters and portfolio_group_rules tables).
-- The organization is the single row of the organizations table (a v1 instance
-- hosts exactly one). Soft-deleted rows (status = 'Deleting') are not exported,
-- nor are projects GitLab no longer has (not_found); references to a project
-- that is not exported are left out with it.
-- Since export_version 2 the document also lists the dismissed issues (to carry
-- the dismissals to v2) and the open ones (so a finding still open under
-- another policy is never dismissed). An issue travels as a whitelist of the
-- keys that identify its finding (ident), never as its raw data: v1 stores a
-- CI/CD variable's value there, and that value must not leave the database.
-- Secret-detection issues (type 7) are counted and never listed.
-- Issue statuses: 1 Detected, 2 In progress, 3 Dismissed, 4 Fixed.
WITH org AS (
  SELECT id, group_path, setting_license FROM organizations ORDER BY id LIMIT 1
),
live AS (
  SELECT p.* FROM organization_selected_projects p, org
  WHERE p.organization_id = org.id AND p.status <> 'Deleting' AND NOT p.not_found
),
grp AS (
  SELECT json_agg(json_build_object(
           'id', g.id, 'id_on_platform', g.id_on_platform,
           'parent_id_on_platform', g.group_id_on_platform,
           'path', g.path, 'name', g.name) ORDER BY g.id) AS j
  FROM groups g, org WHERE g.organization_id = org.id
),
prj AS (
  SELECT json_agg(json_build_object(
           'id', p.id, 'id_on_platform', p.id_on_platform,
           'group_id_on_platform', p.group_id_on_platform,
           'path', p.path, 'name', p.name, 'archived', p.archived) ORDER BY p.id) AS j
  FROM live p
),
ctl AS (
  SELECT c.requirement_id,
         json_agg(json_build_object('id', c.id, 'control_type_id', c.control_type_id, 'conf', c.conf) ORDER BY c.id) AS j
  FROM controls c WHERE c.status <> 'Deleting' GROUP BY c.requirement_id
),
req AS (
  SELECT r.framework_id,
         json_agg(json_build_object('id', r.id, 'name', r.name, 'description', r.description,
                                    'controls', COALESCE(ctl.j, '[]'::json)) ORDER BY r.id) AS j
  FROM requirements r LEFT JOIN ctl ON ctl.requirement_id = r.id
  WHERE r.status <> 'Deleting' GROUP BY r.framework_id
),
fw AS (
  SELECT json_agg(json_build_object(
           'id', f.id, 'name', f.name, 'description', f.description, 'color', f.color,
           'scope_filter', (SELECT json_build_object('match_operator', sf.match_operator, 'topics', sf.topics, 'language_conditions', sf.language_conditions)
                            FROM framework_scope_filters sf WHERE sf.framework_id = f.id),
           'requirements', COALESCE(req.j, '[]'::json),
           'selected_project_ids',   COALESCE((SELECT json_agg(organization_selected_project_id ORDER BY organization_selected_project_id) FROM framework_selected_projects   WHERE framework_id = f.id AND organization_selected_project_id IN (SELECT id FROM live)), '[]'::json),
           'selected_group_ids',     COALESCE((SELECT json_agg(group_id ORDER BY group_id)                                           FROM framework_selected_groups     WHERE framework_id = f.id), '[]'::json),
           'selected_portfolio_ids', COALESCE((SELECT json_agg(portfolio_id ORDER BY portfolio_id)                                   FROM framework_selected_portfolios WHERE framework_id = f.id), '[]'::json)
         ) ORDER BY f.id) AS j
  FROM frameworks f LEFT JOIN req ON req.framework_id = f.id, org
  WHERE f.organization_id = org.id AND f.status <> 'Deleting'
),
pf AS (
  SELECT json_agg(json_build_object(
           'id', p.id, 'name', p.name, 'color', p.color,
           'group_rules',          COALESCE((SELECT json_agg(json_build_object('group_id', group_id, 'exclude_archived', exclude_archived) ORDER BY group_id) FROM portfolio_group_rules WHERE portfolio_id = p.id), '[]'::json),
           'selected_project_ids', COALESCE((SELECT json_agg(organization_selected_project_id ORDER BY organization_selected_project_id) FROM portfolio_selected_projects WHERE portfolio_id = p.id AND organization_selected_project_id IN (SELECT id FROM live)), '[]'::json),
           'selected_group_ids',   COALESCE((SELECT json_agg(group_id ORDER BY group_id) FROM portfolio_selected_groups WHERE portfolio_id = p.id), '[]'::json),
           'excluded_project_ids', COALESCE((SELECT json_agg(organization_selected_project_id ORDER BY organization_selected_project_id) FROM portfolio_excluded_projects WHERE portfolio_id = p.id AND organization_selected_project_id IN (SELECT id FROM live)), '[]'::json)
         ) ORDER BY p.id) AS j
  FROM portfolios p, org WHERE p.organization_id = org.id
),
ag AS (
  SELECT json_agg(json_build_object('gitlab_group_id', a.gitlab_group_id, 'level', a.level) ORDER BY a.gitlab_group_id) AS j
  FROM authorization_gitlab_groups a, org WHERE a.organization_id = org.id
),
-- Every issue of a live control of the organization, on an exported project or
-- on a group. Type 7 never enters this set.
iss AS (
  SELECT i.id, i.project_id, i.group_id, i.policy_issue_type_id, i.control_id, i.current_status_id,
         jsonb_strip_nulls(jsonb_build_object(
           'link', i.data->>'link', 'tag', i.data->>'tag', 'job', i.data->>'job',
           'name', i.data->>'name', 'type', i.data->>'type', 'environment', i.data->>'environment',
           'jobName', i.data->>'jobName',
           'gitlabIncludeLocation', i.data->>'gitlabIncludeLocation',
           'gitlabIncludeType', i.data->>'gitlabIncludeType',
           'gitlabIncludeProject', i.data->>'gitlabIncludeProject',
           'ruleName', i.data->>'ruleName', 'role', i.data->>'role')) AS ident,
         -- the latest status that is not Fixed: Dismissed here, on a Fixed issue,
         -- means "dismissed, then no longer detected" (v1 restores Dismissed if
         -- the finding comes back). Comment-only moves have no status and are skipped.
         (SELECT m.policy_issue_status_id FROM policy_issue_status_moves m
           WHERE m.policy_issue_id = i.id AND m.policy_issue_status_id IN (1, 2, 3)
           ORDER BY m.created_at DESC, m.id DESC LIMIT 1) AS last_live_status
  FROM policy_issues i
  JOIN controls c     ON c.id = i.control_id AND c.status <> 'Deleting'
  JOIN requirements r ON r.id = c.requirement_id AND r.status <> 'Deleting'
  JOIN frameworks f   ON f.id = r.framework_id AND f.status <> 'Deleting'
  JOIN org            ON org.id = f.organization_id
  WHERE i.policy_issue_type_id <> 7
    AND (i.project_id IS NULL OR i.project_id IN (SELECT id FROM live))
),
dis AS (
  SELECT * FROM iss WHERE current_status_id = 3 OR (current_status_id = 4 AND last_live_status = 3)
),
dj AS (
  SELECT json_agg(json_build_object(
           'id', d.id, 'project_id', COALESCE(d.project_id, 0), 'group_path', COALESCE(g.path, ''),
           'issue_type_id', d.policy_issue_type_id, 'control_id', d.control_id, 'ident', d.ident,
           'reason', COALESCE(dm.comment, ''),
           'dismissed_at', COALESCE(to_char(dm.created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), ''),
           'dismissed_by', COALESCE(u.name, ''),
           'fixed_in_v1', d.current_status_id = 4) ORDER BY d.id) AS j
  FROM dis d
  LEFT JOIN groups g ON g.id = d.group_id AND d.project_id IS NULL
  -- who dismissed it: the latest Dismissed move made by a user. A system move
  -- ("Re-detected while previously dismissed") has no user and is used only
  -- when no user move exists.
  LEFT JOIN LATERAL (
    SELECT m.comment, m.created_at, m.user_id FROM policy_issue_status_moves m
    WHERE m.policy_issue_id = d.id AND m.policy_issue_status_id = 3
    ORDER BY (m.user_id IS NOT NULL) DESC, m.created_at DESC, m.id DESC LIMIT 1
  ) dm ON true
  LEFT JOIN users u ON u.id = dm.user_id
),
oj AS (
  SELECT json_agg(json_build_object(
           'id', o.id, 'project_id', o.project_id, 'issue_type_id', o.policy_issue_type_id,
           'control_id', o.control_id, 'ident', o.ident) ORDER BY o.id) AS j
  FROM iss o WHERE o.current_status_id IN (1, 2) AND o.project_id IS NOT NULL
),
sec AS (
  SELECT count(*) AS n
  FROM policy_issues i
  JOIN controls c     ON c.id = i.control_id AND c.status <> 'Deleting'
  JOIN requirements r ON r.id = c.requirement_id AND r.status <> 'Deleting'
  JOIN frameworks f   ON f.id = r.framework_id AND f.status <> 'Deleting'
  JOIN org            ON org.id = f.organization_id
  WHERE i.policy_issue_type_id = 7 AND i.current_status_id = 3
    AND (i.project_id IS NULL OR i.project_id IN (SELECT id FROM live))
)
SELECT json_build_object(
  'export_version', 2,
  'exported_at', to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
  'organization', json_build_object('id', org.id, 'group_path', org.group_path, 'licence_ciphertext', COALESCE(org.setting_license, '')),
  'groups',     COALESCE(grp.j, '[]'::json),
  'projects',   COALESCE(prj.j, '[]'::json),
  'frameworks', COALESCE(fw.j,  '[]'::json),
  'portfolios', COALESCE(pf.j,  '[]'::json),
  'authorized_gitlab_groups', COALESCE(ag.j, '[]'::json),
  'dismissed_issues', COALESCE(dj.j, '[]'::json),
  'open_issues',      COALESCE(oj.j, '[]'::json),
  'dismissed_secret_issue_count', sec.n
)::text
FROM org, grp, prj, fw, pf, ag, dj, oj, sec;
