#!/usr/bin/env python3
"""Regression coverage for the protected Overview/Settings/Scheduler layout."""

import importlib.util
from pathlib import Path

root = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("ultimate_updater_web", root / "web-ui" / "server.py")
server = importlib.util.module_from_spec(spec)
spec.loader.exec_module(server)
page = server.PAGE

assert 'data-page="overview"' in page
assert 'data-page="settings"' in page
assert 'data-page="api"' in page
assert 'data-page="scheduler"' in page
assert 'href="/settings"' in page
assert 'href="/api"' in page
assert 'href="/scheduler"' in page
assert page.count('class="nav-icon"') == 6
assert 'class="nav-icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"' in page
assert '.dashboard-meta .page-nav a .nav-icon' in page
assert 'id="jobs"' in page
primary_nav = page.split('<nav class="page-nav"', 1)[1].split('</nav>', 1)[0]
assert 'href="#jobs" data-anchor="jobs"' not in primary_nav
assert '<span>Jobs</span>' not in primary_nav
assert '<span>API</span>' in primary_nav
assert '<span>Logs</span>' not in primary_nav
assert 'display:flex!important;align-items:center;gap:8px;min-width:0' in page
assert 'id="logout-menu"' in page
assert 'href="https://ko-fi.com/basst"' in page
assert 'target="_blank" rel="noopener noreferrer"' in page
assert 'id="overview-page"' in page
assert 'id="settings-page"' in page
assert 'id="api-page"' in page
assert 'id="api-development-banner"' in page
assert 'API under development — endpoint names and semantics may change before release.' in page
assert '.api-development-banner{' in page
assert 'color:#000' in page
assert 'background:var(--bad)' in page
assert 'text-align:center' in page
assert 'id="scheduler-page"' in page
assert 'id="page-subtitle"' in page
assert 'Automatic checks and updates using the existing Ultimate Updater safety rules.' in page
assert 'Scheduling will be available in a future release.' not in page
assert '/api/schedules' in page
assert '/api/scheduler-targets' in page
assert 'Check all systems' in page
assert 'Check selected' in page
assert 'Update all systems' in page
assert 'Update selected' in page
assert 'function applyPageRoute(push=false,requestedPage=null)' in page
assert "location.pathname==='/settings'" in page
assert "location.pathname==='/api'" in page
assert "location.pathname==='/scheduler'" in page
assert "document.getElementById('settings-page').hidden=page!=='settings'" in page
assert "document.getElementById('api-page').hidden=page!=='api'" in page
assert "document.getElementById('scheduler-page').hidden=page!=='scheduler'" in page
assert "document.querySelector('.dashboard-kpis').hidden=page!=='overview'" in page
assert "applyPageRoute(true,link.dataset.page)" in page
assert 'id="config-form"' in page
assert 'id="config-message"' in page
assert 'WINDOWS_UPDATE_ENABLED' in page
assert "Windows updates" in page
assert 'Windows checks remain available and installation requires explicit enablement.' in page
# Overview keeps status/action content only; management is on Settings.
overview = page.split('id="overview-page"', 1)[1].split('id="settings-page"', 1)[0]
assert 'id="settings-entry"' not in overview
assert 'Manage Ultimate Updater settings' not in overview
assert 'id="config-form"' not in overview
assert 'id="internal-ssh-card"' not in overview
assert 'id="external-panel"' not in overview
assert 'id="internal-ssh-view"' not in overview
assert 'id="targets"' in overview
assert 'id="jobs"' in overview
assert 'No active or recent jobs.' in page
assert "jobStateLabel(j)" in page
assert "Status unresolved" in page
assert "Remote state unavailable" in page
assert 'Starting another update is blocked until the existing job state has been resolved.' in page
assert 'Job status temporarily unavailable. Retrying automatically.' in page
assert 'Job status temporarily unavailable. Showing the last successfully loaded jobs; retrying automatically.' in page
assert 'const firstJobListFailure=!jobsLoadError;jobsLoadError=true;renderJobs();' in page
assert 'const jobListRecovered=jobsLoadError;jobsLoadError=false;renderJobs();' in page
assert "setTimeout(()=>loadJobs(generation),10000)" in page
assert "jobsLoadError=false" in page
load_jobs = page.split('async function loadJobs(generation=authGeneration)', 1)[1].split('\n', 1)[0]
assert 'jobs=sortJobs(d.jobs)' in load_jobs
failure_branch = load_jobs.split('catch(e){', 1)[1]
assert 'jobs=' not in failure_branch
assert 'renderJobs();' in failure_branch and 'setTimeout(()=>loadJobs(generation),10000)' in failure_branch
assert 'const isWindowsTarget=' in page
assert 'const windowsUpdateSection=' in page
assert '<h4>Windows Update</h4>' in page
assert 'Update source' in page
assert 'Windows Update Agent' in page
assert 'Last successful check' in page
assert 'Last known installation' in page
assert 'Installation successful' in page
assert 'Installation failed' in page
assert 'Agent result code' in page
assert 'Post-reboot check successful' in page
assert 'History unavailable' in page
assert 'windowsHistoryTable=' in page
assert 'Update title' in page
assert 'Operation' in page
assert 'HRESULT' in page
assert 'windowsWuaResult=' in page
assert 'windowsHresult=' in page
assert 'History last updated' in page
assert 'Cached history · stale' in page
assert 'windows-history' in page
assert 'api/windows-history/' in page
assert 'post_reboot_verified===true' in page
assert 'Windows Settings may temporarily display outdated update information.' in page
assert '[str(runner), "list", "--cached"]' in (root / 'web-ui' / 'server.py').read_text(encoding='utf-8')
assert 'class="overview-actions-card"' in overview
assert 'id="check-all"' in overview
assert 'id="update-all"' in overview
assert 'id="check-all-selection-summary"' in overview
assert 'id="update-all-selection-summary"' in overview
assert 'class="global-selection-summary"' in overview
assert 'class="global-selection-summary-label">Targets in scope' in overview
assert overview.count('class="global-action-group"') == 2
assert 'role="status" aria-live="polite"' in overview
assert 'loadGlobalActionSelectionPreviews()' in page
assert 'previewIncludedItems' in page
assert 'previewEffectiveCount' in page
assert 'effective_count' in page
assert 'targets in scope' in page
assert 'updateGlobalActionSelectionSummary(data,scope)' in page
assert 'loadGlobalActionSelectionPreviews();scheduleUpdaterVersionCheck()' in page
settings = page.split('id="settings-page"', 1)[1].split('id="api-page"', 1)[0]
api = page.split('id="api-page"', 1)[1].split('id="scheduler-page"', 1)[0]
api_banner = 'API under development — endpoint names and semantics may change before release.'
assert api_banner in api
assert api_banner not in overview
assert api_banner not in settings
assert api_banner not in page.split('id="scheduler-page"', 1)[1]
assert 'id="config-form"' in settings
assert 'class="management-form open"' in settings
assert 'class="summary dashboard-kpis"' not in settings
assert 'Open editor' not in settings
assert 'id="internal-ssh-card"' in settings
assert 'id="internal-ssh-view"' in settings
assert 'id="external-panel"' in settings
assert 'id="target-add"' in settings
assert '<h2 class="settings-management-title">' not in settings
assert 'Settings' not in settings.split('id="config-panel"', 1)[0]
assert 'Configure the existing Ultimate Updater behavior.' not in settings
assert 'class="settings-config-intro section-title"' not in settings
assert '<section class="global-actions"' not in settings
assert '<button id="internal-ssh-back" type="button">Close</button>' in settings
assert '#settings-page .connection-management-grid' in page
assert "groupData.title==='Host'" in page
assert "groupData.title==='Target filters'" in page
assert "groupData.title==='Containers / LXC'" not in page.split('function buildConfigForm', 1)[1].split('function configField', 1)[0]
assert "await ensureSession();showDashboard();applyPageRoute();" in page
assert 'class="summary dashboard-kpis" hidden' not in page
summary = page.split('id="overview-page"', 1)[1].split('id="settings-page"', 1)[0]
assert 'class="summary dashboard-kpis"' in summary
assert summary.count('class="metric"') == 6
assert '.dashboard-kpis { grid-template-columns:repeat(6,minmax(0,1fr))' in page
assert '.dashboard-kpis .metric' in page
assert '#settings-page #config-form.management-form.open' in page
assert 'settings-group-wide' in page
assert 'grid-template-columns:repeat(2,minmax(0,1fr))' in page
assert '#settings-page #config-form.management-form.open { grid-template-columns:1fr }' in page
assert 'background:#151d34e8' in page
assert 'min-width:112px' in page
assert '.page-nav a.active' in page
assert 'id="api-token-form"' in api
assert 'id="api-token-secret"' in api
assert 'id="api-token-list"' in api
assert 'https://github.com/BassT23/Proxmox/blob/develop/docs/api-v1.md' in api
for endpoint in ('/api/v1/status-summary', '/api/v1/status', '/api/v1/jobs',
                 '/api/v1/jobs/{id}', '/api/v1/jobs/{id}/log',
                 '/api/v1/updater-version', '/api/v1/capabilities'):
    assert endpoint in api
# Scheduler exposes only the supported full check/update controls.
scheduler = page.split('id="scheduler-page"', 1)[1].split('<footer', 1)[0]
assert 'class="summary dashboard-kpis"' not in scheduler
assert 'name="time"' in scheduler
assert 'name="days"' in scheduler
assert scheduler.count('name="month_days"') == 31
assert 'Days of month' in scheduler
assert 'month days take precedence over weekdays' in scheduler
assert 'Select all visible' in scheduler
assert 'schedule-target-table' in scheduler
assert 'schedule-selected' in scheduler
assert 'name="type"' in scheduler
assert 'name="check_lifecycle_mode"' in scheduler
assert 'Read-only (recommended)' in scheduler
assert 'Normal check' in scheduler
assert 'Normal checks may temporarily start stopped guests' in scheduler
assert "originalCheckLifecycleMode='read_only'" in page
assert "check_lifecycle_mode==='normal'" in page
assert 'Check mode:' in page
assert 'id="scheduler-timezone"' not in scheduler
assert '<span>Timezone</span>' not in scheduler
assert '.scheduler-summary{display:grid;grid-template-columns:repeat(3' in page
assert "new Intl.DateTimeFormat('en-US'" in page
assert 'formatToParts(date)' in page
assert "part('year')" not in page
assert "return'—'" in page
assert '/api/schedules' in page
assert 'name="frequency"' not in scheduler
assert 'name="day"' not in scheduler
assert 'single system' not in scheduler.lower()

print("web page structure regression tests: PASS")
