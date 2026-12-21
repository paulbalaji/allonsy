"use strict";

const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const composer = $("#composer");
const sourceField = $("#source");
const profileEditor = $("#profile-editor");
const subscriptionForm = $("#subscription-form");
const detailsEditor = $("#library-details-editor");
const sizeFormat = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 });
const displayOrder = new Intl.Collator(undefined, { numeric: true, sensitivity: "base" });
const fileDateFormat = new Intl.DateTimeFormat(undefined, { dateStyle: "long" });
let snapshot = { jobs: [], media: [], profiles: [], subscriptions: [], worker_active: false, destination: "~/Movies" };
let lastState = "";
let lastLibrary = "";
let refreshing = false;
let running = false;
let currentLog = null;
let pendingLinks = [];
let converting = false;
let nextAutomaticCheck = 0;
let editingFile = null;
let metadataRequest = 0;
let usageRequest = 0;
let trayEnabled = false;
let lastTrayStatus = "";
let fileDates = new Map();
let fileDatesKey = null;
let pendingFileDatesKey = null;

async function request(op, payload = {}) {
  const message = { op, ...payload };
  const result = await (window.allonsyRequest ? window.allonsyRequest(message) : window.webkit.messageHandlers.allonsy.postMessage(message));
  const response = typeof result === "string" ? JSON.parse(result) : result;
  if (!response.ok) throw new Error(response.message);
  return response.data;
}

function element(tag, css, value) {
  const el = document.createElement(tag);
  if (css) el.className = css;
  if (value != null) el.textContent = value;
  return el;
}

function notify(message = "", error = false) {
  const notice = $("#notice");
  notice.textContent = message;
  notice.hidden = !message;
  notice.classList.toggle("error", error);
}

async function command(op, payload, success) {
  try {
    notify();
    await request(op, payload);
    if (success) notify(success);
    return true;
  } catch (error) {
    notify(error.message ?? String(error), true);
    return false;
  } finally {
    await refresh();
  }
}

async function run(op, payload) {
  if (running) return;
  running = true;
  render();
  try {
    await command(op, payload);
  } finally {
    running = false;
    await refresh();
    render();
  }
}

function sourcesChanged(jobs) {
  return jobs.length !== snapshot.jobs.length || jobs.some(({ job }, i) => {
    const previous = snapshot.jobs[i].job;
    return job.id !== previous.id || job.sources[0] !== previous.sources[0];
  });
}

async function refresh() {
  if (refreshing) return;
  refreshing = true;
  try {
    const data = await request("snapshot");
    const { media, home, platform, ...state } = data;
    const serialized = JSON.stringify(state);
    const library = JSON.stringify({ media, home, platform });
    if (serialized === lastState && library === lastLibrary) return;

    // Source groups also depend on jobs, which can disappear without removing their files.
    const updateLibrary = library !== lastLibrary ||
      ($("#library-group").value === "source" && sourcesChanged(data.jobs));
    lastState = serialized;
    lastLibrary = library;
    snapshot = data;
    render();
    if (updateLibrary) renderLibrary();
  } catch (error) {
    notify(error.message ?? String(error), true);
  } finally {
    refreshing = false;
  }
}

function button(label, handler, { disabled = false, key } = {}) {
  const control = element("button", "", label);
  control.type = "button";
  control.disabled = disabled;
  if (key) control.dataset.control = key;
  control.addEventListener("click", handler);
  return control;
}

function row(title, detail) {
  const item = element("div", "row");
  const text = element("div", "item-text");
  const heading = element("strong", "item-title", title);
  heading.title = title;
  const caption = element("span", "item-detail", detail);
  caption.title = detail;
  const actions = element("div", "actions");
  text.append(heading, caption);
  item.append(text, actions);
  return { item, text, actions };
}

function rowControl(list, key) {
  return $$("[data-control]", list).find(control => control.dataset.control === key);
}

function rows(selector, children, empty) {
  const list = $(selector);
  const focused = list.contains(document.activeElement) ? document.activeElement.dataset.control : null;
  list.replaceChildren(...(children.length ? children : [element("div", "empty", empty)]));
  if (focused) rowControl(list, focused)?.focus({ preventScroll: true });
}

function fileName(path) {
  return path.split(/[\\/]/).pop() || path;
}

function compactPath(path) {
  if (!snapshot.home) return path;
  const separator = snapshot.platform === "windows" ? "\\" : "/";
  return path.startsWith(`${snapshot.home}${separator}`) ? `~${path.slice(snapshot.home.length)}` : path;
}

function render() {
  const busy = running || snapshot.worker_active;
  const queued = snapshot.jobs.filter(({ job }) => job.status === "queued").length;
  $("#run-queue").disabled = busy || queued === 0;
  $("#retry-failed").disabled = !snapshot.jobs.some(({ job }) => job.status === "failed");
  $("#run-due").disabled = busy || !snapshot.subscriptions.some(source => source.enabled !== false);
  $("#automatic-checks").checked = !!snapshot.auto_check_subscriptions;
  $("#queue-count").textContent = snapshot.jobs.length ? `${queued} queued · ${snapshot.jobs.length} total` : "No downloads yet";
  $("#default-destination").textContent = compactPath(snapshot.destination);
  $("#default-destination").title = snapshot.destination;
  $("#default-destination").setAttribute("aria-label", snapshot.destination);
  updateTrayStatus(queued, busy);
  fillProfiles();

  const mediaByJob = new Map();
  for (const file of snapshot.media) {
    const key = String(file.job_id);
    if (!mediaByJob.has(key)) mediaByJob.set(key, []);
    mediaByJob.get(key).push(file);
  }
  const order = $("#queue-order").value;
  const orderedJobs = snapshot.jobs.map(view => {
    const output = mediaByJob.get(String(view.job.id)) ?? [];
    const source = view.job.sources[0] ?? `Job ${view.job.id}`;
    const title = output.length === 1 ? fileName(output[0].path) : source;
    return { ...view, output, title };
  });
  if (order === "newest") orderedJobs.reverse();
  if (order === "status") {
    const rank = ["running", "queued", "paused", "failed", "complete", "cancelled"];
    orderedJobs.sort((left, right) => rank.indexOf(left.job.status) - rank.indexOf(right.job.status));
  }
  if (order === "title") orderedJobs.sort((left, right) => displayOrder.compare(left.title, right.title));
  if (order === "progress") orderedJobs.sort((left, right) => (right.progress ?? -1) - (left.progress ?? -1));
  const jobs = orderedJobs.map(({ job, progress, playlist_position, output, title }) => {
    const extra = job.sources.length > 1 ? ` · +${job.sources.length - 1} sources` : "";
    const destination = job.options.output_dir ? ` · ${compactPath(job.options.output_dir)}` : "";
    const entry = playlist_position ? ` · Item ${playlist_position.item}/${playlist_position.total}` : "";
    const item = row(title, `Job ${job.id}${extra}${destination}${entry}`);
    item.item.classList.add("queue-row");
    const statuses = { queued: "Queued", running: "Running", complete: "Complete", failed: "Failed", paused: "Paused", cancelled: "Cancelled" };
    const interrupted = job.status === "running" && !snapshot.worker_active;
    const jobStatus = interrupted ? "failed" : job.status;
    item.item.dataset.status = jobStatus;
    let status = statuses[jobStatus];
    if (interrupted) status = "Interrupted";
    else if (job.interruption) status = job.interruption === "pause" ? "Pausing…" : "Cancelling…";
    else if (jobStatus === "running" && progress != null) status = `Running · ${Math.round(progress)}%`;
    item.actions.before(element("span", `status ${jobStatus}`, status));
    if (jobStatus === "running") {
      const bar = element("progress");
      bar.max = 100;
      if (progress != null) bar.value = progress;
      bar.setAttribute("aria-label", `Download progress for job ${job.id}`);
      item.item.prepend(bar);
    }
    if (output.length === 1) item.actions.append(button("Open file", () => command("open", { id: output[0].id }), { key: `open-${job.id}` }));
    if (output.length > 1) item.actions.append(button("View files", () => {
      const search = $("#search");
      search.value = "";
      $("#library-favorites").setAttribute("aria-pressed", "false");
      renderLibrary();
      goTo("library");
      search.focus();
    }, { key: `library-${job.id}` }));
    if (jobStatus !== "queued") item.actions.append(button("View log", () => showLog(job.id, { opening: true }), { key: `log-${job.id}` }));
    if (jobStatus === "failed") item.actions.append(button("Retry", () => run("retry", { id: job.id }), { disabled: busy, key: `retry-${job.id}` }));
    if (jobStatus === "running") {
      const action = { id: job.id, attempt: job.attempt };
      item.actions.append(button("Pause", () => command("pause", action), { disabled: !!job.interruption, key: `pause-${job.id}` }));
      item.actions.append(button("Cancel", () => command("cancel", action), { disabled: !!job.interruption, key: `cancel-${job.id}` }));
    }
    if (jobStatus === "paused") item.actions.append(button("Resume", () => run("resume_job", { id: job.id }), { disabled: busy, key: `resume-${job.id}` }));
    if (jobStatus !== "running") item.actions.append(button("Remove", () => command("remove", { id: job.id }), { key: `remove-${job.id}` }));
    return item.item;
  });
  rows("#jobs", jobs, "Your queue is empty. Add a source above or use allonsy queue add in the terminal.");

  const profiles = snapshot.profiles.map(profile => {
    const detail = [profile.match_url || profile.match_host, profile.options.audio_format || profile.options.container, profile.options.format, profile.options.output_dir && compactPath(profile.options.output_dir)].filter(Boolean).join(" · ");
    const item = row(profile.name, detail || "Default download settings");
    item.actions.append(button("Edit profile", () => editProfile(profile), { key: `edit-${profile.name}` }),
      button("Remove", () => command("profile_remove", { name: profile.name }, "Profile removed."), { key: `remove-profile-${profile.name}` }));
    return item.item;
  });
  rows("#profile-list", profiles, "Save a profile to reuse your download settings.");

  const orderedSubscriptions = [...snapshot.subscriptions];
  const subscriptionOrder = $("#subscription-order").value;
  if (subscriptionOrder === "name" || subscriptionOrder === "source") {
    orderedSubscriptions.sort((left, right) => displayOrder.compare(left[subscriptionOrder], right[subscriptionOrder]));
  }
  if (subscriptionOrder === "interval") orderedSubscriptions.sort((left, right) => left.every_hours - right.every_hours);
  if (subscriptionOrder === "next") {
    const nextCheck = subscription => subscription.enabled === false ? Infinity : Math.max(0, subscription.next_due ?? 0);
    orderedSubscriptions.sort((left, right) => nextCheck(left) - nextCheck(right));
  }
  const subscriptions = orderedSubscriptions.map(subscription => {
    const next = subscription.enabled === false ? " · Checks paused" : subscription.next_due > 0
      ? ` · Next check ${new Date(subscription.next_due * 1000).toLocaleString()}` : " · Ready to check";
    const label = `${subscription.source} · Every ${subscription.every_hours}h${next}`;
    const item = row(subscription.name, label);
    item.actions.append(button("Check now", () => run("subscription_run", { name: subscription.name }), { disabled: busy || subscription.enabled === false, key: `check-${subscription.name}` }),
      button("Reconcile", () => run("subscription_reconcile", { name: subscription.name }), { disabled: busy || subscription.enabled === false, key: `reconcile-${subscription.name}` }),
      button(subscription.enabled === false ? "Enable checks" : "Pause checks", () => command("subscription_active", {
        name: subscription.name, enabled: subscription.enabled === false,
      }), { key: `active-${subscription.name}` }),
      button("Remove", () => command("subscription_remove", { name: subscription.name }, "Subscription removed."), { key: `remove-sub-${subscription.name}` }));
    return item.item;
  });
  rows("#subscription-list", subscriptions, "No subscription sources yet.");
}

function fillProfiles() {
  for (const select of $$("[data-profiles]")) {
    const selected = select.value;
    const names = snapshot.profiles.map(({ name }) => name);
    if (JSON.stringify([...select.options].slice(1).map(option => option.value)) === JSON.stringify(names)) continue;
    select.replaceChildren(new Option("Automatic", ""), ...names.map(name => new Option(name, name)));
    if (names.includes(selected)) select.value = selected;
  }
}

function renderLibrary() {
  const query = $("#search").value.trim().toLocaleLowerCase();
  const favorites = $("#library-favorites").getAttribute("aria-pressed") === "true";
  const files = [...snapshot.media].reverse().filter(file => (!favorites || file.favorite) &&
    [file.path, file.notes ?? "", ...(file.tags ?? [])].some(value => value.toLocaleLowerCase().includes(query)));
  const groupBy = $("#library-group").value;
  if (groupBy === "date") {
    const key = snapshot.media.map(file => file.id).join(",");
    if (key && key !== fileDatesKey && key !== pendingFileDatesKey && !$("#library").hidden) void loadFileDates(key);
    files.sort((left, right) => (fileDates.get(String(right.id)) ?? -Infinity) - (fileDates.get(String(left.id)) ?? -Infinity));
  }
  const jobSources = groupBy === "source" ? new Map(snapshot.jobs.map(({ job }) => [job.id, job.sources[0]])) : null;
  const groups = new Map();
  for (const file of files) {
    let label = "";
    if (groupBy === "folder") label = compactPath(file.path.slice(0, Math.max(file.path.lastIndexOf("/"), file.path.lastIndexOf("\\")))) || "Root folder";
    if (groupBy === "tag") label = file.tags?.[0] || "Untagged";
    if (groupBy === "source") label = jobSources.get(file.job_id) || "Imported files";
    if (groupBy === "date") {
      const date = fileDates.get(String(file.id));
      label = date != null ? fileDateFormat.format(date) : pendingFileDatesKey ? "Reading file dates…" : "Unknown date";
    }
    if (!groups.has(label)) groups.set(label, []);
    groups.get(label).push(file);
  }
  const sizes = files.filter(file => typeof file.bytes === "number");
  const indexedSize = sizes.length ? sizeFormat.format(sizes.reduce((sum, file) => sum + file.bytes, 0) / 1_000_000) + " MB indexed" : "";
  $("#library-summary").textContent = [files.length ? files.length + (files.length === 1 ? " file" : " files") : "", indexedSize].filter(Boolean).join(" · ");
  const items = [...groups.entries()].flatMap(([folder, group]) => {
    const heading = folder ? [element("h3", "library-group", folder)] : [];
    return [...heading, ...group.map(renderFile)];
  });
  playableFiles = [...groups.values()].flat();
  updatePlayerNavigation();
  rows("#media", items, query ? "No files match this search." : favorites ? "No favorites yet." : "Completed downloads and imported files will appear here.");
}

async function loadFileDates(key) {
  pendingFileDatesKey = key;
  try {
    const dates = await request("library_dates");
    if (pendingFileDatesKey !== key) return;
    fileDates = new Map(dates.map(({ id, modified_at }) => [String(id), new Date(modified_at * 1000).getTime()])
      .filter(([, date]) => Number.isFinite(date)));
  } catch (error) {
    if (pendingFileDatesKey !== key) return;
    fileDates.clear();
    if (!$("#library").hidden && $("#library-group").value === "date") notify(error.message ?? String(error), true);
  }
  fileDatesKey = key;
  pendingFileDatesKey = null;
  renderLibrary();
}

function renderFile(file) {
  const size = typeof file.bytes === "number" ? sizeFormat.format(file.bytes / 1_000_000) + " MB" : "";
  const detail = [compactPath(file.path), size, ...(file.tags ?? [])].filter(Boolean).join(" · ");
  const item = row(fileName(file.path), detail);
  const favorite = button(file.favorite ? "★" : "☆", () => command("library_favorite", { id: file.id, enabled: !file.favorite }), { key: `favorite-${file.id}` });
  favorite.classList.add("favorite-button");
  favorite.title = file.favorite ? "Remove favorite" : "Add favorite";
  favorite.setAttribute("aria-label", favorite.title);
  favorite.setAttribute("aria-pressed", String(!!file.favorite));
  item.actions.append(button("Play", () => playLibraryFile(file), { key: `play-${file.id}` }),
    button("Open file", () => command("open", { id: file.id }), { key: `media-${file.id}` }),
    button("Convert file", () => convertFile(file), { disabled: converting, key: `convert-${file.id}` }),
    button("Send to phone", () => openTransfer(file), { key: `transfer-${file.id}` }),
    button(!snapshot.platform || snapshot.platform === "macos" ? "Show in Finder" : "Show in folder", () => command("reveal", { id: file.id }), { key: `reveal-${file.id}` }),
    button("Details", () => editDetails(file), { key: `tags-${file.id}` }), favorite);
  return item.item;
}

function editDetails(file) {
  editingFile = file;
  metadataRequest += 1;
  $("#library-metadata").replaceChildren();
  $("#probe-library-file").disabled = false;
  const input = detailsEditor.elements.namedItem("tags");
  $("#library-details-title").textContent = fileName(file.path);
  input.value = (file.tags ?? []).join(", ");
  detailsEditor.elements.namedItem("notes").value = file.notes ?? "";
  detailsEditor.hidden = false;
  input.focus();
}

function closeDetails() {
  metadataRequest += 1;
  detailsEditor.hidden = true;
  rowControl($("#media"), `tags-${editingFile?.id}`)?.focus();
  editingFile = null;
}

async function readLibraryMetadata() {
  if (!editingFile) return;
  const current = ++metadataRequest;
  const control = $("#probe-library-file");
  const panel = $("#library-metadata");
  control.disabled = true;
  panel.textContent = "Reading media metadata…";
  try {
    const data = await request("library_metadata", { id: editingFile.id });
    if (current !== metadataRequest) return;
    const duration = Number(data.format?.duration);
    const tracks = (data.streams ?? []).map(track => [
      track.codec_type, track.codec_name, track.width && track.height ? `${track.width} × ${track.height}` : null,
      track.channels ? `${track.channels} channels` : null, track.tags?.language,
    ].filter(Boolean).join(" · ")).filter(Boolean);
    const tags = Object.entries(data.format?.tags ?? {}).map(([name, value]) => `${name} · ${value}`);
    const values = [data.format?.format_name, Number.isFinite(duration) ? `${sizeFormat.format(duration)} seconds` : null,
      data.chapters?.length ? `${data.chapters.length} chapters` : null, ...tracks, ...tags].filter(Boolean);
    const list = element("ul", "metadata-list");
    list.append(...values.map(value => element("li", "", value)));
    panel.replaceChildren(values.length ? list : element("p", "", "No metadata found."));
  } catch (error) {
    if (current === metadataRequest) panel.textContent = error.message ?? String(error);
  } finally {
    if (current === metadataRequest) control.disabled = false;
  }
}

async function scanLibraryUsage() {
  const current = ++usageRequest;
  const scan = $("#library-scan");
  const status = $("#library-metrics-status");
  const duplicates = $("#library-duplicates");
  scan.disabled = true;
  $("#library-metrics").hidden = false;
  status.textContent = "Scanning library files…";
  duplicates.replaceChildren();
  try {
    const metrics = await request("library_metrics");
    if (current !== usageRequest) return;
    status.textContent = [
      `${metrics.available} available`, `${metrics.missing} missing`, `${metrics.unreadable} unreadable or changed`,
      `${sizeFormat.format(Number(metrics.bytes) / 1_000_000)} MB indexed`,
      `${metrics.duplicates.length} duplicate ${metrics.duplicates.length === 1 ? "group" : "groups"}`,
    ].join(" · ");
    const paths = new Map(snapshot.media.map(file => [file.id, file.path]));
    for (const group of metrics.duplicates) {
      duplicates.append(element("li", "", group.ids.map(id => paths.has(id) ? compactPath(paths.get(id)) : `File ${id}`).join(" · ")));
    }
  } catch (error) {
    if (current === usageRequest) status.textContent = error.message ?? String(error);
  } finally {
    scan.disabled = false;
  }
}

async function convertFile(file) {
  converting = true;
  renderLibrary();
  try {
    const basename = fileName(file.path).replace(/\.[^.]+$/, "");
    const output = await request("save_file", { name: `${basename}-converted.mp4` });
    if (output) {
      notify("Converting file…");
      await request("convert", { id: file.id, output });
      notify("Converted file saved.");
    }
  } catch (error) {
    notify(error.message ?? String(error), true);
  } finally {
    converting = false;
    renderLibrary();
  }
}

async function searchLibrarySubtitles(event) {
  event.preventDefault();
  const form = event.currentTarget;
  const query = form.elements.namedItem("query").value.trim();
  if (!query) return;
  const submit = $("button[type=submit]", form);
  const status = $("#library-subtitle-status");
  const results = $("#library-subtitle-results");
  const language = form.elements.namedItem("language").value.trim();
  const embedded = form.elements.namedItem("embedded").checked;
  const filter = $("#search").value.trim();
  const search = { source: query };
  if (language) search.language = language;
  if (embedded) {
    search.embedded = true;
    if (filter) search.media_ids = playableFiles.map(file => file.id);
    if (JSON.stringify(search).length > 64_000) {
      results.replaceChildren();
      status.textContent = "Narrow the library search to scan fewer files.";
      return;
    }
  }
  submit.disabled = true;
  status.textContent = embedded ? "Searching files and embedded subtitle tracks…" : "Searching subtitle files…";
  results.replaceChildren();
  try {
    const response = await request("library_search_subtitles", search);
    const matches = embedded ? response.hits : response;
    const files = new Map(snapshot.media.map(file => [file.id, file]));
    for (const match of matches) {
      const file = files.get(match.id);
      if (!file) continue;
      const result = element("li", "");
      const time = sizeFormat.format(match.seconds);
      result.append(button(`${fileName(file.path)} · ${time}s`, () => playLibraryFile(file, { startAt: match.seconds })),
        element("span", "item-detail", match.track));
      results.append(result);
    }
    const count = results.childElementCount;
    if (embedded && !response.complete) {
      status.textContent = `${count} ${count === 1 ? "match" : "matches"} before the scan timed out. Narrow the library search to scan fewer files.`;
    } else status.textContent = count ? `${count} matching ${count === 1 ? "file" : "files"}` : "No matching subtitles.";
  } catch (error) {
    status.textContent = error.message ?? String(error);
  } finally {
    submit.disabled = false;
  }
}

const playerPanel = $("#library-player");
const mediaPlayer = $("#library-player-media");
const playerStatus = $("#library-player-status");
const playerChapters = $("#library-player-chapters");
const playerTranscript = $("#library-player-transcript");
const playerBookmarks = $("#library-player-bookmarks");
const seekControl = $("#library-player-seek");
const timeline = $("#library-player-timeline");
const hoverPreview = $("#library-player-hover");
const positionWrites = new Map();
let playableFiles = [];
let playback = null;

function relativeLibraryFile(offset) {
  const index = playableFiles.findIndex(file => file.id === playback?.file.id);
  return index >= 0 ? playableFiles[index + offset] : undefined;
}

function updatePlayerNavigation() {
  const previous = relativeLibraryFile(-1);
  const next = relativeLibraryFile(1);
  $("#previous-library-file").disabled = !previous;
  $("#next-library-file").disabled = !next;
  $("#library-player-navigation").hidden = !previous && !next;
}

function playRelativeFile(offset) {
  const file = relativeLibraryFile(offset);
  if (file) playLibraryFile(file);
}

function stopPreview(endpoint) {
  if (endpoint) fetch(endpoint + "close", { method: "POST", credentials: "omit", keepalive: true }).catch(() => {});
}

function releasePreview(session) {
  session.controller.abort();
  window.clearTimeout(session.timer);
  window.clearTimeout(session.hoverTimer);
  stopPreview(session.endpoint);
  session.endpoint = "";
  mediaPlayer.removeAttribute("src");
  mediaPlayer.replaceChildren();
  mediaPlayer.load();
  mediaPlayer.hidden = true;
  timeline.hidden = true;
  hoverPreview.hidden = true;
  $("img", hoverPreview).removeAttribute("src");
  for (const details of [playerChapters, playerTranscript, playerBookmarks]) {
    details.hidden = true;
    details.open = false;
    $("div", details).replaceChildren();
  }
}

function releasePlayback() {
  if (!playback) return;
  const session = playback;
  savePlaybackPosition(session);
  playback = null;
  releasePreview(session);
}

function savePlaybackPosition(session, finished = false) {
  if (!session?.activated) return;
  const position = finished || mediaPlayer.ended ? 0 : Math.round(mediaPlayer.currentTime * 1000);
  if (!Number.isSafeInteger(position) || position < 0 || position === session.position) return;
  session.position = position;
  const id = session.file.id;
  const previous = positionWrites.get(id);
  const submit = () => request("playback_position", { id, position_ms: position });
  const write = (previous ? previous.then(submit) : submit())
    .catch(() => {
      if (playback === session && session.position === position) session.position = null;
    })
    .finally(() => { if (positionWrites.get(id) === write) positionWrites.delete(id); });
  positionWrites.set(id, write);
}

async function searchLibraryBookmarks(event) {
  event.preventDefault();
  const form = event.currentTarget;
  const status = $("#library-bookmark-status");
  const results = $("#library-bookmark-results");
  const submit = $("button[type=submit]", form);
  submit.disabled = true;
  status.textContent = "Searching bookmarks…";
  results.replaceChildren();
  try {
    const hits = await request("library_search_bookmarks", { source: form.elements.namedItem("query").value.trim() });
    const files = new Map(snapshot.media.map(file => [file.id, file]));
    for (const hit of hits) {
      const file = files.get(hit.id);
      if (!file) continue;
      const seconds = hit.position_ms / 1000;
      const result = element("li");
      result.append(button(`${hit.label} · ${playerTimestamp(seconds)}`, () => playLibraryFile(file, { startAt: seconds })),
        element("span", "item-detail", fileName(file.path)));
      results.append(result);
    }
    status.textContent = results.childElementCount ? "" : "No matching bookmarks.";
  } catch (error) {
    status.textContent = error.message;
  } finally {
    submit.disabled = false;
  }
}

function renderPlayerBookmarks(session) {
  const list = $("#library-player-bookmark-list");
  showPlayerIndex(list, session.bookmarks.map(mark => ({
    seconds: mark.position_ms / 1000,
    label: mark.label,
    remove: () => changePlayerBookmark(session, mark.position_ms, null),
  })), "No bookmarks yet.");
}

async function changePlayerBookmark(session, position_ms, label) {
  if (!session?.activated || session.changingBookmark) return;
  const status = $("#library-player-bookmark-status");
  const form = $("#library-player-bookmark-form");
  const submit = $("button[type=submit]", form);
  session.changingBookmark = true;
  submit.disabled = true;
  try {
    const data = await request("playback_bookmark", { id: session.file.id, position_ms, name: label });
    if (playback !== session) return;
    session.bookmarks = data.bookmarks;
    status.textContent = label === null ? "Bookmark removed." : "Bookmark saved.";
    if (label !== null) form.reset();
    renderPlayerBookmarks(session);
  } catch (error) {
    if (playback === session) status.textContent = error.message;
  } finally {
    if (playback === session) submit.disabled = false;
    session.changingBookmark = false;
  }
}

function closePlayer(restoreFocus = false) {
  const file = playback?.file;
  releasePlayback();
  playerPanel.hidden = true;
  if (restoreFocus && file) $(`[data-control="play-${file.id}"]`)?.focus();
}

function failPreview(session, message) {
  if (playback !== session) return;
  savePlaybackPosition(session);
  session.activated = false;
  releasePreview(session);
  playerStatus.textContent = message;
}

function seekPreview(seconds) {
  if (Number.isFinite(seconds) && Number.isFinite(mediaPlayer.duration)) {
    mediaPlayer.currentTime = Math.min(Math.max(0, seconds), mediaPlayer.duration);
  }
}

function showTimelinePreview(seconds) {
  const session = playback;
  const duration = mediaPlayer.duration;
  if (!session?.endpoint || !Number.isFinite(duration) || duration <= 0) return;
  const image = $("img", hoverPreview);
  hoverPreview.hidden = false;
  $("output", hoverPreview).textContent = playerTimestamp(seconds);
  const step = Math.max(1, Math.ceil(duration / 24));
  const frame = Math.floor(Math.min(seconds, Math.max(0, duration - 0.2)) / step) * step;
  if (session.hoverFrame === frame) return;
  session.hoverFrame = frame;
  image.hidden = true;
  queueTimelineFrame(session);
}

function queueTimelineFrame(session) {
  window.clearTimeout(session.hoverTimer);
  if (session.loadingFrame || session.hoverFrame === null) return;
  session.hoverTimer = window.setTimeout(() => {
    if (playback !== session || hoverPreview.hidden || !session.endpoint) return;
    const frame = session.hoverFrame;
    const image = new Image(192, 108);
    image.crossOrigin = "anonymous";
    image.alt = "";
    session.loadingFrame = true;
    function complete(loaded) {
      session.loadingFrame = false;
      if (playback !== session || hoverPreview.hidden) return;
      if (frame !== session.hoverFrame) queueTimelineFrame(session);
      else if (loaded) $("img", hoverPreview).replaceWith(image);
    }
    image.addEventListener("load", () => complete(true), { once: true });
    image.addEventListener("error", () => complete(false), { once: true });
    image.src = session.endpoint + "thumbnail/" + frame;
  }, 140);
}

function playerTimestamp(seconds) {
  const whole = Math.max(0, Math.floor(seconds));
  const hours = Math.floor(whole / 3600);
  const minutes = Math.floor(whole / 60) % 60;
  const secs = String(whole % 60).padStart(2, "0");
  return hours ? `${hours}:${String(minutes).padStart(2, "0")}:${secs}` : `${minutes}:${secs}`;
}

function showPlayerIndex(panel, entries, empty) {
  if (entries.length === 0) {
    panel.replaceChildren(element("p", "", empty));
    return;
  }
  const list = element("ol");
  for (const { seconds, label, remove } of entries) {
    const row = element("li");
    const control = button("", () => seekPreview(seconds));
    const time = element("time", "", playerTimestamp(seconds));
    time.dateTime = `PT${Math.max(0, seconds)}S`;
    control.append(time, element("span", "", label));
    row.append(control);
    if (remove) {
      const deletion = button("Remove", remove);
      deletion.setAttribute("aria-label", `Remove bookmark ${label}`);
      row.append(deletion);
    }
    list.append(row);
  }
  panel.replaceChildren(list);
}

playerChapters.addEventListener("toggle", async () => {
  const session = playback;
  if (!playerChapters.open || !session?.ready || session.chaptersRequested) return;
  const list = $("#library-player-chapter-list");
  session.chaptersRequested = true;
  list.replaceChildren(element("p", "", "Reading chapters…"));
  try {
    const metadata = await request("library_metadata", { id: session.file.id });
    if (playback !== session || session.controller.signal.aborted) return;
    const entries = (metadata.chapters ?? []).map((chapter, index) => ({
      label: chapter.tags?.title || chapter.tags?.TITLE || `Chapter ${index + 1}`,
      seconds: chapter.start_time == null ? NaN : Number(chapter.start_time),
    })).filter(({ seconds }) => Number.isFinite(seconds));
    showPlayerIndex(list, entries, "No chapters found.");
  } catch (error) {
    if (playback === session && !session.controller.signal.aborted) list.replaceChildren(element("p", "", error.message));
  }
});

playerTranscript.addEventListener("toggle", () => {
  const session = playback;
  const track = $("track", mediaPlayer);
  if (!playerTranscript.open || !track || !session || session.transcriptRequested) return;
  const list = $("#library-player-transcript-list");
  session.transcriptRequested = true;
  const render = () => {
    const cues = Array.from(track.track.cues ?? []).map(cue => ({
      label: cue.getCueAsHTML().textContent,
      seconds: cue.startTime,
    })).filter(({ label, seconds }) => label.trim() && Number.isFinite(seconds));
    showPlayerIndex(list, cues, "No subtitle text found.");
  };
  const fail = () => list.replaceChildren(element("p", "", "The subtitle transcript could not be read."));
  if (track.readyState === HTMLTrackElement.LOADED) render();
  else if (track.readyState === HTMLTrackElement.ERROR) fail();
  else {
    list.replaceChildren(element("p", "", "Reading subtitles…"));
    const options = { once: true, signal: session.controller.signal };
    track.addEventListener("load", render, options);
    track.addEventListener("error", fail, options);
    if (track.track.mode === "disabled") track.track.mode = "hidden";
  }
});

async function checkPreview(session) {
  try {
    const response = await fetch(session.endpoint + "status", { credentials: "omit", cache: "no-store", signal: session.controller.signal });
    if (!response.ok) throw new Error("The player stopped. Select Play to try again.");
    const state = await response.json();
    if (playback !== session) return;
    if (state.state === "missing_tool") {
      failPreview(session, "Install FFmpeg to play this file in Allonsy.");
      return;
    }
    if (state.state === "failed") {
      failPreview(session, "This file could not be prepared for playback. Open it in your system player.");
      return;
    }
    if (state.state === "ready" && !session.ready) {
      const saved = await session.details;
      if (playback !== session || session.controller.signal.aborted) return;
      session.ready = true;
      if (state.subtitle) {
        const track = element("track");
        track.kind = "subtitles";
        track.srclang = "und";
        track.label = "Subtitles";
        track.src = session.endpoint + "captions.vtt";
        mediaPlayer.append(track);
      }
      mediaPlayer.addEventListener("loadedmetadata", () => {
        playerChapters.hidden = false;
        playerTranscript.hidden = !state.subtitle;
        session.position = saved.position_ms;
        session.bookmarks = saved.bookmarks;
        session.activated = true;
        const start = session.startAt ?? saved.position_ms / 1000;
        if (start > 0 && start < mediaPlayer.duration) seekPreview(start);
        playerBookmarks.hidden = false;
        if (saved.unavailable) {
          playerStatus.textContent = "Saved playback position and bookmarks could not be read.";
        }
        renderPlayerBookmarks(session);
        seekControl.max = mediaPlayer.duration;
        seekControl.value = mediaPlayer.currentTime;
        timeline.hidden = !Number.isFinite(mediaPlayer.duration) || mediaPlayer.duration <= 0 || !mediaPlayer.videoWidth;
      }, { once: true, signal: session.controller.signal });
      mediaPlayer.hidden = false;
      mediaPlayer.src = session.endpoint + "media";
      playerStatus.textContent = "";
      mediaPlayer.play().catch(() => {});
    }
    session.timer = window.setTimeout(() => checkPreview(session), session.ready ? 15_000 : 500);
  } catch (error) {
    if (!session.controller.signal.aborted) failPreview(session, error.message);
  }
}

async function playLibraryFile(file, { transcode = false, startAt } = {}) {
  releasePlayback();
  const details = Promise.resolve(positionWrites.get(file.id))
    .then(() => request("playback_details", { id: file.id }))
    .catch(() => ({ position_ms: 0, bookmarks: [], unavailable: true }));
  const session = { file, transcode, startAt, details, lastProgress: Date.now(), controller: new AbortController() };
  playback = session;
  playerPanel.hidden = false;
  const title = $("#library-player-title");
  title.textContent = fileName(file.path);
  title.focus();
  playerPanel.scrollIntoView({ block: "nearest" });
  playerStatus.textContent = transcode ? "Preparing a compatible preview…" : "Preparing playback…";
  $("#library-player-bookmark-status").textContent = "";
  $("#library-player-bookmark-form").reset();
  $("#library-player-bookmark-form button").disabled = false;
  mediaPlayer.toggleAttribute("data-audio", /\.(?:aac|flac|m4a|mp3|oga|ogg|opus|wav)$/i.test(file.path));
  updatePlayerNavigation();
  try {
    const target = mediaPlayer.canPlayType('video/mp4; codecs="avc1.4d401e, mp4a.40.2"') ? "mp4" : "webm";
    const { endpoint } = await request("player_open", { id: file.id, player_target: target, transcode });
    if (typeof endpoint !== "string" || !/^http:\/\/127\.0\.0\.1:[1-9]\d{0,4}\/[a-f0-9]{32}\/$/.test(endpoint)) {
      throw new Error("The local player could not start.");
    }
    if (playback !== session) {
      stopPreview(endpoint);
      return;
    }
    session.endpoint = endpoint;
    await checkPreview(session);
  } catch (error) {
    failPreview(session, error.message);
  }
}

mediaPlayer.addEventListener("error", () => {
  const session = playback;
  if (!session?.endpoint || !mediaPlayer.error) return;
  if (session.transcode) failPreview(session, "This file could not be played in Allonsy. Open it in your system player.");
  else playLibraryFile(session.file, { transcode: true, startAt: mediaPlayer.currentTime || session.startAt });
});
mediaPlayer.addEventListener("ended", () => {
  savePlaybackPosition(playback, true);
  if ($("#autoplay-library-files").checked) playRelativeFile(1);
});
mediaPlayer.addEventListener("pause", () => savePlaybackPosition(playback));
mediaPlayer.addEventListener("timeupdate", () => {
  const session = playback;
  if (!session?.activated) return;
  if (!session.draggingTimeline) seekControl.value = mediaPlayer.currentTime;
  if (Date.now() - session.lastProgress >= 5000) {
    session.lastProgress = Date.now();
    savePlaybackPosition(session);
  }
});
seekControl.addEventListener("input", () => {
  const seconds = Number(seekControl.value);
  seekPreview(seconds);
  showTimelinePreview(seconds);
});
seekControl.addEventListener("pointerdown", () => { if (playback) playback.draggingTimeline = true; });
window.addEventListener("pointerup", () => { if (playback) playback.draggingTimeline = false; });
window.addEventListener("pointercancel", () => { if (playback) playback.draggingTimeline = false; });
seekControl.addEventListener("pointermove", event => {
  const rect = seekControl.getBoundingClientRect();
  const fraction = Math.min(1, Math.max(0, (event.clientX - rect.left) / rect.width));
  showTimelinePreview(fraction * mediaPlayer.duration);
});
function hideTimelinePreview() {
  hoverPreview.hidden = true;
  if (playback) {
    window.clearTimeout(playback.hoverTimer);
    playback.hoverFrame = null;
  }
}
seekControl.addEventListener("pointerleave", hideTimelinePreview);
seekControl.addEventListener("blur", hideTimelinePreview);
$("#library-player-bookmark-form").addEventListener("submit", event => {
  event.preventDefault();
  const seconds = mediaPlayer.currentTime;
  const label = event.currentTarget.elements.namedItem("label").value.trim() || playerTimestamp(seconds);
  changePlayerBookmark(playback, Math.round(seconds * 1000), label);
});
$("#close-library-player").addEventListener("click", () => closePlayer(true));
$("#previous-library-file").addEventListener("click", () => playRelativeFile(-1));
$("#next-library-file").addEventListener("click", () => playRelativeFile(1));
window.addEventListener("pagehide", () => closePlayer());

function showDestination(form, value = "") {
  form.dataset.destination = value;
  const caption = $("[data-destination]", form);
  caption.textContent = value || (form === composer ? "Profile or default destination" : "Default destination");
  caption.title = value;
  $("[data-reset-directory]", form).hidden = !value;
}

function getOptions(form) {
  const values = {};
  if (form.dataset.destination) values.output_dir = form.dataset.destination;
  for (const field of $$("[data-option]", form)) {
    const key = field.dataset.option;
    if (field.type === "checkbox") values[key] = field.checked;
    else if (form === composer && key === "audio_format" && field.value === "inherit") continue;
    else if (key === "headers") {
      const headers = field.value.split(/\r?\n/).map(header => header.trim()).filter(Boolean);
      if (headers.length) values.headers = headers;
    }
    else if (key === "section") {
      const ranges = field.value.split(/\r?\n/).map(range => range.trim()).filter(Boolean).map(range => `*${range.replace(/^\*/, "")}`);
      if (ranges.length === 1) values.section = ranges[0];
      if (ranges.length > 1) values.sections = ranges;
    } else if (field.value.trim()) values[key] = field.value.trim();
  }
  return values;
}

function editProfile(profile) {
  const options = profile?.options ?? {};
  profileEditor.reset();
  const name = profileEditor.elements.namedItem("name");
  if (profile) profileEditor.dataset.profileName = profile.name;
  else delete profileEditor.dataset.profileName;
  name.value = profile?.name ?? "";
  profileEditor.elements.namedItem("match_host").value = profile?.match_host ?? "";
  profileEditor.elements.namedItem("match_url").value = profile?.match_url ?? "";
  name.readOnly = Boolean(profile);
  $("#profile-editor-title").textContent = profile ? `Edit ${profile.name}` : "New profile";
  showDestination(profileEditor, options.output_dir ?? "");
  for (const field of $$("[data-option]", profileEditor)) {
    const value = options[field.dataset.option];
    if (field.type === "checkbox") field.checked = Boolean(value);
    else if (field.dataset.option === "headers") field.value = (value ?? []).join("\n");
    else if (field.dataset.option === "section") {
      const ranges = options.sections?.length ? options.sections : value ? [value] : [];
      field.value = ranges.map(range => range.replace(/^\*/, "")).join("\n");
    }
    else {
      if (field.tagName === "SELECT") {
        $("[data-stored-value]", field)?.remove();
        if (value && ![...field.options].some(option => option.value === value)) {
          const option = new Option(value, value);
          option.dataset.storedValue = "";
          field.add(option);
        }
      }
      field.value = value ?? "";
    }
  }
  $("details", profileEditor).open = true;
  profileEditor.hidden = false;
  name.focus();
  profileEditor.scrollIntoView({ block: "nearest" });
}

function closeProfileEditor() {
  const name = profileEditor.dataset.profileName;
  const edit = name === undefined ? null : rowControl($("#profile-list"), `edit-${name}`);
  profileEditor.hidden = true;
  (edit ?? $("#new-profile")).focus();
}

async function showLog(id, { opening = false } = {}) {
  currentLog = id;
  try {
    const text = await request("log", { id });
    if (currentLog !== id) return;
    const title = $("#log-title");
    title.textContent = `Job ${id} log`;
    $("#log-lines").textContent = text || "No log output yet.";
    $("#log").hidden = false;
    if (opening) title.focus();
  } catch (error) {
    notify(error.message ?? String(error), true);
  }
}

function goTo(page) {
  if (page !== "library") closePlayer();
  if (page !== "library") void closeTransfer();
  const openingLibrary = page === "library" && $("#library").hidden;
  for (const view of $$(".page")) view.hidden = view.id !== page;
  for (const control of $$("[data-page]")) {
    const active = control.dataset.page === page;
    control.classList.toggle("active", active);
    if (active) control.setAttribute("aria-current", "page");
    else control.removeAttribute("aria-current");
  }
  if (openingLibrary && $("#library-group").value === "date") {
    fileDatesKey = null;
    renderLibrary();
  }
  window.scrollTo(0, 0);
}

let inspectedSource = "";
let playlistSource = "";
let playlistPreviewSource = "";
let selectedPlaylist = [];
let clipDuration = 0;
let clipDraft = [];
let savedClips = [];
let clipSource = "";
const clipStart = $("#clip-start");
const clipEnd = $("#clip-end");

function clipTime(seconds) {
  const hours = Math.floor(seconds / 3600);
  const minutes = String(Math.floor(seconds / 60) % 60).padStart(2, "0");
  const remainder = String(seconds % 60).padStart(2, "0");
  return (hours ? String(hours) + ":" : "") + minutes + ":" + remainder;
}

function renderClips() {
  $("#clip-start-time").textContent = clipTime(clipStart.valueAsNumber);
  $("#clip-end-time").textContent = clipTime(clipEnd.valueAsNumber);
  const endAfterStart = clipEnd.valueAsNumber > clipStart.valueAsNumber;
  const duplicate = clipDraft.some(([start, end]) => clipStart.valueAsNumber === start && clipEnd.valueAsNumber === end);
  $("#add-clip").disabled = !endAfterStart || duplicate || clipDraft.length >= 20;
  $("#use-clips").disabled = clipDraft.length === 0;
  $("#clip-ranges").replaceChildren(...clipDraft.map(([start, end], index) => {
    const item = element("li", "", clipTime(start) + " to " + clipTime(end));
    const remove = button("Remove range", () => {
      clipDraft.splice(index, 1);
      renderClips();
      const remaining = $$("#clip-ranges button");
      (remaining[Math.min(index, remaining.length - 1)] ?? $("#clip-title")).focus();
    });
    remove.setAttribute("aria-label", "Remove range " + clipTime(start) + " to " + clipTime(end));
    item.append(remove);
    return item;
  }));
}

function closeClips() {
  $("#clip-selection").hidden = true;
  $("#edit-clips").focus();
}

$("#edit-clips").addEventListener("click", () => {
  if (inspectedSource !== sourceField.value.trim() || !clipDuration) return;
  clipStart.max = clipDuration - 1;
  clipEnd.max = clipDuration;
  clipStart.value = 0;
  clipEnd.value = clipDuration;
  clipDraft = [...savedClips];
  $("#clip-selection").hidden = false;
  renderClips();
  $("#clip-title").focus();
});
for (const slider of [clipStart, clipEnd]) slider.addEventListener("input", renderClips);
$("#add-clip").addEventListener("click", () => {
  clipDraft.push([clipStart.valueAsNumber, clipEnd.valueAsNumber]);
  renderClips();
  $("#clip-ranges li:last-child button").focus();
});
$("#close-clips").addEventListener("click", closeClips);
$("#use-clips").addEventListener("click", () => {
  if (inspectedSource !== sourceField.value.trim() || pendingLinks.length > 1) return closeClips();
  clipSource = inspectedSource;
  savedClips = [...clipDraft];
  clipField.value = savedClips.map(([start, end]) => clipTime(start) + "-" + clipTime(end)).join("\n");
  $("details", composer).open = true;
  closeClips();
});

function closeInspection() {
  $("#inspection").hidden = true;
  $("#clip-selection").hidden = true;
  $("#inspect").focus();
}

function selectFormat(format) {
  const audioOnly = format.vcodec === "none" && format.acodec !== "none";
  const videoOnly = format.acodec === "none" && format.vcodec !== "none";
  $("[data-option=format]", composer).value = videoOnly ? `${format.format_id}+bestaudio/${format.format_id}` : format.format_id;
  $("[data-option=audio_format]", composer).value = audioOnly ? "best" : "";
  $("#selected-format").textContent = `Selected format ${format.format_id}`;
  $("#selected-format").hidden = false;
  closeInspection();
}

for (const form of [composer, profileEditor]) {
  $("[data-options]", form).append($("#options-template").content.cloneNode(true));
  const chooseDirectory = $("[data-choose-directory]", form);
  chooseDirectory.addEventListener("click", async () => {
    try {
      const path = await request("choose_directory");
      if (path) showDestination(form, path);
    } catch (error) {
      notify(error.message ?? String(error), true);
    }
  });
  $("[data-reset-directory]", form).addEventListener("click", () => {
    showDestination(form);
    chooseDirectory.focus();
  });
}
const audioExtraction = $("[data-option=audio_format]", composer);
audioExtraction.prepend(new Option("Use profile setting", "inherit", true, true));
const clipField = $("[data-option=section]", composer);
clipField.addEventListener("input", () => { clipSource = ""; savedClips = []; });

function linksIn(text) {
  const found = [];
  for (const line of text.split(/\r?\n/)) {
    const source = line.trim();
    if (source.startsWith("#")) continue;
    if (/^[\w-]{11}$/.test(source)) {
      found.push(source);
    } else {
      for (const token of source.split(/\s+/)) {
        if (!/^https?:\/\//i.test(token)) continue;
        try {
          new URL(token);
          found.push(token);
        } catch {
          // Ignore malformed links in pasted text.
        }
      }
    }
  }
  return [...new Set(found)];
}

function showPendingLinks(links) {
  pendingLinks = links;
  $("#link-review").hidden = links.length < 2;
  $("#link-count").textContent = `${links.length} links ready to queue`;
  $("#pending-links").replaceChildren(...links.map((link, index) => {
    const item = element("li");
    const remove = button("Remove link", () => {
      const keep = links.filter(candidate => candidate !== link);
      stageLinks(keep);
      $$("#pending-links button")[Math.min(index, keep.length - 1)]?.focus();
    });
    remove.setAttribute("aria-label", "Remove link " + (index + 1));
    item.append(element("span", "", link), remove);
    return item;
  }));
  $("#inspect").disabled = links.length > 1;
  $("#inspect-playlist").disabled = links.length > 1;
}

function stageLinks(links) {
  if (!links.length) return notify("No video links found.", true);
  if (links.length > 100) return notify("Add up to 100 links at a time.", true);
  notify();
  sourceField.value = links[0];
  showPendingLinks(links.length > 1 ? links : []);
  resetSourceSelection(links.length > 1);
  sourceField.focus();
}

async function updateClipboardHint() {
  try {
    $("#intake-hint").textContent = await request("clipboard_available") ? "Clipboard available · Drop links here" : "Or drop links here";
  } catch {
    $("#intake-hint").textContent = "Or drop links here";
  }
}

$("#paste-links").addEventListener("click", async () => {
  try {
    stageLinks(linksIn(await request("paste_links")));
  } catch (error) {
    notify(error.message ?? String(error), true);
  }
});
$("#clear-links").addEventListener("click", () => {
  sourceField.value = "";
  sourceField.dispatchEvent(new Event("input"));
  sourceField.focus();
});
const downloadsPage = $("#downloads");
document.addEventListener("paste", event => {
  if (downloadsPage.hidden) return;
  if (event.target !== sourceField && event.target instanceof Element && event.target.closest("input, textarea, select, [contenteditable]")) return;
  const text = event.clipboardData?.getData("text/uri-list") || event.clipboardData?.getData("text/plain") || "";
  const links = linksIn(text);
  if (event.target === sourceField && links.length === 1 && text.trim() === links[0]) return;
  if (!links.length) return;
  event.preventDefault();
  stageLinks(links);
});
let dragDepth = 0;
function isLinkDrag(event) {
  const types = [...(event.dataTransfer?.types ?? [])];
  return types.includes("text/uri-list") || types.includes("text/plain");
}
document.addEventListener("dragenter", event => {
  if (downloadsPage.hidden || !isLinkDrag(event)) return;
  event.preventDefault();
  dragDepth++;
  composer.classList.add("accepting-drop");
});
document.addEventListener("dragleave", () => {
  dragDepth = Math.max(0, dragDepth - 1);
  if (!dragDepth) composer.classList.remove("accepting-drop");
});
document.addEventListener("dragover", event => {
  if (downloadsPage.hidden || !isLinkDrag(event)) return;
  event.preventDefault();
  event.dataTransfer.dropEffect = "copy";
});
document.addEventListener("drop", event => {
  event.preventDefault();
  dragDepth = 0;
  composer.classList.remove("accepting-drop");
  if (downloadsPage.hidden || !isLinkDrag(event)) return;
  const text = event.dataTransfer.getData("text/uri-list") || event.dataTransfer.getData("text/plain");
  stageLinks(linksIn(text));
});
window.addEventListener("focus", updateClipboardHint);
document.addEventListener("copy", () => setTimeout(updateClipboardHint, 0));
updateClipboardHint();

for (const control of $$("[data-page]")) control.addEventListener("click", () => goTo(control.dataset.page));
$("#search").addEventListener("input", renderLibrary);
$("#library-subtitle-search").addEventListener("submit", searchLibrarySubtitles);
$("#library-bookmark-search").addEventListener("submit", searchLibraryBookmarks);
$("#library-group").addEventListener("change", () => {
  fileDatesKey = null;
  renderLibrary();
});
$("#library-favorites").addEventListener("click", event => {
  const pressed = event.currentTarget.getAttribute("aria-pressed") === "true";
  event.currentTarget.setAttribute("aria-pressed", String(!pressed));
  renderLibrary();
});
$("#library-import").addEventListener("click", async () => {
  try {
    const source = await request("choose_file");
    if (source) await command("library_import", { source }, "File added to library.");
  } catch (error) {
    notify(error.message ?? String(error), true);
  }
});
$("#library-export").addEventListener("click", async () => {
  try {
    const output = await request("save_file", { name: "allonsy-library.json" });
    if (output) await command("library_export", { output }, "Library list saved.");
  } catch (error) {
    notify(error.message ?? String(error), true);
  }
});
$("#cancel-library-details").addEventListener("click", closeDetails);
$("#probe-library-file").addEventListener("click", readLibraryMetadata);
$("#library-scan").addEventListener("click", scanLibraryUsage);
$("#close-library-metrics").addEventListener("click", () => {
  usageRequest += 1;
  $("#library-metrics").hidden = true;
  if (!$("#library-scan").disabled) $("#library-scan").focus();
});
detailsEditor.addEventListener("submit", async event => {
  event.preventDefault();
  if (!editingFile) return;
  const submit = $("[type=submit]", detailsEditor);
  submit.disabled = true;
  const tags = detailsEditor.elements.namedItem("tags").value;
  const notes = detailsEditor.elements.namedItem("notes").value;
  if (await command("library_tags", { id: editingFile.id, tags, notes }, "File details saved.")) closeDetails();
  submit.disabled = false;
});
function resetSourceSelection(batch = false) {
  if (clipSource && (sourceField.value.trim() !== clipSource || batch)) {
    clipSource = "";
    savedClips = [];
    clipField.value = "";
  }
  if (playlistPreviewSource && (sourceField.value.trim() !== playlistPreviewSource || batch)) {
    $("#playlist-selection").hidden = true;
    playlistPreviewSource = "";
  }
  if (playlistSource && (sourceField.value.trim() !== playlistSource || batch)) {
    $("[data-option=playlist_items]", composer).value = "";
    $("[data-option=playlist]", composer).checked = false;
    $("#selected-playlist").hidden = true;
    $("#playlist-selection").hidden = true;
    selectedPlaylist = [];
    playlistSource = "";
  }
  if (inspectedSource && (sourceField.value.trim() !== inspectedSource || batch)) {
    $("#inspection").hidden = true;
    $("#clip-selection").hidden = true;
    if (!$("#selected-format").hidden) {
      $("[data-option=format]", composer).value = "";
      audioExtraction.value = "inherit";
    }
    $("#selected-format").hidden = true;
    inspectedSource = "";
  }
}
sourceField.addEventListener("input", () => {
  if (pendingLinks.length) showPendingLinks([]);
  resetSourceSelection();
});
const signInOptions = $$("[data-option=cookies_file], [data-option=cookies_browser], [data-option=headers], [data-option=extractor_args]", composer);
function inspectionInputs() {
  const result = { source: sourceField.value.trim() };
  const profile = composer.elements.namedItem("profile").value;
  if (profile) result.profile = profile;
  const options = {};
  const configured = getOptions(composer);
  for (const field of signInOptions) {
    const name = field.dataset.option;
    if (configured[name]) options[name] = configured[name];
  }
  if (Object.keys(options).length) result.options = options;
  return result;
}

composer.elements.namedItem("profile").addEventListener("change", () => resetSourceSelection(true));
for (const field of signInOptions) field.addEventListener("input", () => resetSourceSelection(true));
$("[data-option=format]", composer).addEventListener("input", () => { $("#selected-format").hidden = true; });
$("#inspect").addEventListener("click", async () => {
  const inputs = inspectionInputs();
  const { source } = inputs;
  if (!source) return $("#source").reportValidity();
  $("#inspect").disabled = true;
  $("#inspect").textContent = "Inspecting…";
  notify();
  try {
    const media = await request("inspect", inputs);
    if (JSON.stringify(inspectionInputs()) !== JSON.stringify(inputs) || pendingLinks.length > 1) return;
    inspectedSource = source;
    clipDuration = Number.isFinite(media.duration) ? Math.floor(media.duration) : 0;
    $("#edit-clips").hidden = clipDuration < 1;
    const title = $("#inspection-title");
    title.textContent = media.title || "Available formats";
    $("#inspection-source").textContent = `${media.formats.length} formats`;
    rows("#format-list", [...media.formats].reverse().map(format => {
      const detail = [format.format_note, format.fps && `${format.fps} fps`, format.vcodec !== "none" && format.vcodec, format.acodec !== "none" && format.acodec].filter(Boolean).join(" · ");
      const item = row([format.resolution, format.ext, `Format ${format.format_id}`].filter(Boolean).join(" · "), detail);
      item.actions.append(button(`Use ${format.format_id}`, () => selectFormat(format)));
      return item.item;
    }), "No formats available.");
    $("#inspection").hidden = false;
    title.focus();
  } catch (error) {
    notify(error.message ?? String(error), true);
  } finally {
    $("#inspect").disabled = pendingLinks.length > 1;
    $("#inspect").textContent = "Inspect formats";
  }
});
$("#close-inspection").addEventListener("click", closeInspection);

function playlistCheckboxes() {
  return $$("input[type=checkbox]", $("#playlist-entries"));
}

function updatePlaylistSelection() {
  const entries = playlistCheckboxes();
  $("#toggle-playlist").textContent = entries.every(entry => entry.checked) ? "Clear selection" : "Select all";
  $("#use-playlist").disabled = !entries.some(entry => entry.checked);
}

function closePlaylist() {
  $("#playlist-selection").hidden = true;
  $("#inspect-playlist").focus();
}

$("#inspect-playlist").addEventListener("click", async event => {
  const inputs = inspectionInputs();
  const { source } = inputs;
  if (!source) return sourceField.reportValidity();
  const opener = event.currentTarget;
  opener.disabled = true;
  try {
    const entries = await request("inspect_playlist", inputs);
    if (JSON.stringify(inspectionInputs()) !== JSON.stringify(inputs) || pendingLinks.length > 1) return;
    playlistPreviewSource = source;
    $("#playlist-entries").replaceChildren(...entries.map(entry => {
      const label = element("label", "row");
      const checkbox = element("input");
      checkbox.type = "checkbox";
      checkbox.value = String(entry.index);
      checkbox.checked = selectedPlaylist.includes(checkbox.value);
      label.append(checkbox, `${entry.index}. ${entry.title || "Untitled entry"}`);
      return label;
    }));
    updatePlaylistSelection();
    $("#playlist-selection").hidden = false;
    $("#playlist-title").focus();
  } catch (error) {
    notify(error.message ?? String(error), true);
  } finally {
    opener.disabled = pendingLinks.length > 1;
  }
});
$("#playlist-entries").addEventListener("change", updatePlaylistSelection);
$("#toggle-playlist").addEventListener("click", () => {
  const entries = playlistCheckboxes();
  const checked = !entries.every(entry => entry.checked);
  for (const entry of entries) entry.checked = checked;
  updatePlaylistSelection();
});
$("#close-playlist").addEventListener("click", closePlaylist);
$("#use-playlist").addEventListener("click", () => {
  if (sourceField.value.trim() !== playlistPreviewSource || pendingLinks.length > 1) return closePlaylist();
  selectedPlaylist = playlistCheckboxes().filter(entry => entry.checked).map(entry => entry.value);
  playlistSource = sourceField.value.trim();
  $("[data-option=playlist_items]", composer).value = selectedPlaylist.join(",");
  $("[data-option=playlist]", composer).checked = true;
  const count = selectedPlaylist.length;
  $("#selected-playlist").textContent = `${count} playlist ${count === 1 ? "entry" : "entries"} selected`;
  $("#selected-playlist").hidden = false;
  closePlaylist();
});
composer.addEventListener("submit", async event => {
  event.preventDefault();
  const submit = $("[type=submit]", composer);
  const batch = pendingLinks.length > 1;
  const sources = batch ? { sources: pendingLinks } : { source: sourceField.value };
  const payload = { ...sources, profile: composer.elements.namedItem("profile").value || null, options: getOptions(composer) };
  if (audioExtraction.value === "") payload.disable_audio_extraction = true;
  submit.disabled = true;
  if (await command(batch ? "enqueue_batch" : "enqueue", payload, "Added to queue.")) {
    sourceField.value = "";
    sourceField.dispatchEvent(new Event("input"));
    sourceField.focus();
  }
  submit.disabled = false;
});
$("#run-queue").addEventListener("click", () => run("run", {}));
$("#retry-failed").addEventListener("click", () => command("retry_failed", {}, "Failed jobs moved to the queue."));
$("#queue-order").addEventListener("change", render);
document.addEventListener("keydown", event => {
  if (downloadsPage.hidden || event.key !== "Enter" || (!event.metaKey && !event.ctrlKey) || $("#run-queue").disabled) return;
  if (event.target instanceof Element && event.target.closest("input, textarea, select, [contenteditable]")) return;
  event.preventDefault();
  run("run", {});
});
$("#refresh-log").addEventListener("click", () => showLog(currentLog));
$("#close-log").addEventListener("click", () => {
  const opener = rowControl($("#jobs"), `log-${currentLog}`) ?? $("#source");
  currentLog = null;
  $("#log").hidden = true;
  opener.focus();
});

$("#new-profile").addEventListener("click", () => editProfile());
$("#backup-save").addEventListener("click", async () => {
  try {
    const include_playback = $("#backup-playback").checked;
    const output = await request("save_file", { name: "allonsy-backup.json" });
    if (output) await command("backup_save", { output, ...(include_playback && { include_playback }) }, "Backup saved.");
  } catch (error) {
    notify(error.message ?? String(error), true);
  }
});
const backupRestore = $("#backup-restore-form");
let backupSelection = null;

$("#backup-restore").addEventListener("click", async event => {
  const opener = event.currentTarget;
  opener.disabled = true;
  try {
    const source = await request("choose_file");
    if (!source) return;
    backupSelection = { source, destination: null };
    backupRestore.reset();
    $("details", backupRestore).open = false;
    $("#backup-new-root-name").textContent = "";
    $("#backup-restore-file").textContent = source.split(/[\\/]/).at(-1);
    backupRestore.hidden = false;
    $("#backup-restore-title").focus();
  } catch (error) {
    notify(error.message ?? String(error), true);
  } finally {
    opener.disabled = false;
  }
});

$("#backup-new-root").addEventListener("click", async () => {
  const selection = backupSelection;
  try {
    const folder = await request("choose_directory");
    if (!folder || !selection || backupSelection !== selection) return;
    selection.destination = folder;
    $("#backup-new-root-name").textContent = folder;
  } catch (error) {
    notify(error.message ?? String(error), true);
  }
});

function closeBackupRestore() {
  backupSelection = null;
  backupRestore.hidden = true;
}

$("#backup-restore-cancel").addEventListener("click", () => {
  closeBackupRestore();
  $("#backup-restore").focus();
});
backupRestore.addEventListener("submit", async event => {
  event.preventDefault();
  if (!backupSelection || event.submitter.disabled) return;
  const { source, destination } = backupSelection;
  const remap = $("details", backupRestore).open;
  const old_root = $("#backup-old-root").value.trim();
  if (remap && (!old_root || !destination)) {
    notify("Enter the original folder and choose the new folder.", true);
    return;
  }
  const paths = remap ? { old_root, new_root: destination } : {};
  const opener = $("#backup-restore");
  const controls = [opener, ...$$("button, input", backupRestore)];
  for (const control of controls) control.disabled = true;
  const label = event.submitter.textContent;
  event.submitter.textContent = "Restoring…";
  try {
    if (await command("backup_restore", { source, ...paths }, "Backup entries added.")) closeBackupRestore();
  } finally {
    for (const control of controls) control.disabled = false;
    event.submitter.textContent = label;
    if (!$("#profiles").hidden) (backupRestore.hidden ? opener : event.submitter).focus();
  }
});
$("#cancel-profile").addEventListener("click", closeProfileEditor);
profileEditor.addEventListener("submit", async event => {
  event.preventDefault();
  const submit = $("[type=submit]", profileEditor);
  const name = profileEditor.dataset.profileName ?? profileEditor.elements.namedItem("name").value.trim();
  const matchHost = profileEditor.elements.namedItem("match_host").value.trim();
  const matchUrl = profileEditor.elements.namedItem("match_url").value.trim();
  const payload = { name, options: getOptions(profileEditor) };
  if (matchHost) payload.match_host = matchHost;
  if (matchUrl) payload.match_url = matchUrl;
  if (!name && profileEditor.dataset.profileName === undefined) return notify("Enter a name.", true);
  submit.disabled = true;
  if (await command("profile_save", payload, "Profile saved.")) closeProfileEditor();
  submit.disabled = false;
});

subscriptionForm.addEventListener("submit", async event => {
  event.preventDefault();
  const input = new FormData(subscriptionForm);
  const submit = $("[type=submit]", subscriptionForm);
  submit.disabled = true;
  if (await command("subscription_add", { name: input.get("name"), source: input.get("source"), profile: input.get("profile") || null, every_hours: Number(input.get("every_hours")) }, "Subscription added.")) subscriptionForm.reset();
  submit.disabled = false;
});
$("#run-due").addEventListener("click", () => run("subscription_run", {}));
$("#subscription-order").addEventListener("change", render);
$("#automatic-checks").addEventListener("change", async event => {
  const setting = event.currentTarget;
  setting.disabled = true;
  await command("subscription_auto_check", { enabled: setting.checked });
  setting.checked = !!snapshot.auto_check_subscriptions;
  setting.disabled = false;
  nextAutomaticCheck = 0;
});

async function checkForUpdates() {
  await refresh();
  const now = Date.now();
  if (snapshot.auto_check_subscriptions && !snapshot.worker_active && !running && now >= nextAutomaticCheck &&
      snapshot.subscriptions.some(source => source.enabled !== false && source.next_due <= now / 1000)) {
    nextAutomaticCheck = now + 60_000;
    await run("subscription_run", {});
  }
}

function trayJobs() {
  return {
    active: snapshot.worker_active ? snapshot.jobs.find(({ job }) => job.status === "running") : null,
    paused: snapshot.jobs.find(({ job }) => job.status === "paused"),
  };
}

function updateTrayStatus(queued, busy) {
  if (!window.allonsyHasTray) return;
  const { active, paused } = trayJobs();
  let activity = "Idle";
  if (active?.job.interruption) activity = active.job.interruption === "pause" ? "Pausing…" : "Cancelling…";
  else if (active?.progress != null) activity = `Downloading · ${Math.round(active.progress)}%`;
  else if (busy) activity = "Working…";
  else if (paused) activity = "Download paused";
  const status = {
    summary: `${activity} · ${queued} queued`,
    run: queued > 0 && !busy,
    pause: !!active && !active.job.interruption,
    resume: !!paused && !busy,
  };
  const signature = JSON.stringify(status);
  if (signature === lastTrayStatus) return;
  lastTrayStatus = signature;
  request("tray_status", status).catch(() => { lastTrayStatus = ""; });
}

function showTraySetting({ available, enabled }) {
  trayEnabled = enabled;
  $("#tray-enabled").checked = enabled;
  $("#tray-option").hidden = !available;
}

window.allonsyTrayAvailability = (available, enabled) => showTraySetting({ available, enabled });
window.allonsyTrayRefresh = refresh;
window.allonsyTrayAction = async action => {
  if (action === "paste") {
    goTo("downloads");
    $("#paste-links").click();
    return;
  }
  await refresh();
  if (action === "run") {
    $("#run-queue").click();
  } else if (action === "pause" || action === "resume") {
    const jobs = trayJobs();
    const match = action === "pause" ? jobs.active : jobs.paused;
    if (match) rowControl($("#jobs"), `${action}-${match.job.id}`)?.click();
  }
};

async function initializeTray() {
  if (!window.allonsyHasTray) return;
  try {
    showTraySetting(await request("tray_get"));
  } catch {
    $("#tray-option").hidden = true;
  }
}

$("#tray-enabled").addEventListener("change", async event => {
  const input = event.currentTarget;
  input.disabled = true;
  try {
    showTraySetting(await request("tray_set", { enabled: input.checked }));
  } catch (error) {
    input.checked = trayEnabled;
    notify(error.message ?? String(error), true);
  } finally {
    input.disabled = false;
  }
});

render();
renderLibrary();
initializeTray();
checkForUpdates();
window.setInterval(checkForUpdates, 1500);

function showDownloadTools(result, justInstalled = false) {
  const panel = $("#download-setup");
  const help = $("#download-setup-help");
  const bundled = result.bundled_tools;
  $("#download-engine").hidden = !result.bundled_yt_dlp;
  panel.hidden = result.missing.length === 0;
  if (panel.hidden) return;
  $("#download-setup-title").textContent = bundled ? "Repair download tools" : "Set up download tools";
  $("#download-setup-status").textContent = `Missing ${result.missing.join(", ")}.`;
  $("#setup-install").hidden = !result.manager_available;
  $("#setup-guide").hidden = bundled || result.manager_available;
  if (bundled) {
    help.textContent = "Reinstall Allonsy from the disk image to restore the bundled tools.";
  } else if (justInstalled) {
    help.textContent = "Reopen Allonsy if your package manager has just updated your environment.";
  } else if (result.platform === "macos") {
    help.textContent = result.manager_available ? "Allonsy uses Homebrew to install missing packages and reuses the tools already available." : "Install Homebrew, then check again.";
  } else if (result.platform === "windows") {
    help.textContent = result.manager_available ? "Allonsy installs missing packages with WinGet and accepts their package agreements." : "Set up WinGet with Microsoft App Installer, then check again.";
  } else {
    help.textContent = "Install the missing tools with your package manager, then check again.";
  }
}

async function checkDownloadTools(operation = "setup_status", interactive = false) {
  const status = $("#download-setup-status");
  const failure = $("#download-setup-error");
  const install = $("#setup-install");
  const guide = $("#setup-guide");
  const check = $("#setup-check");
  check.disabled = install.disabled = guide.disabled = true;
  failure.hidden = true;
  const installing = operation === "setup_install";
  const previousStatus = status.textContent;
  if (installing) status.textContent = "Installing download tools…";
  try {
    const result = await request(operation);
    showDownloadTools(result, installing);
    if (result.missing.length === 0 && interactive) {
      notify("Download tools are ready.");
      if (!$("#downloads").hidden) sourceField.focus();
    }
  } catch (error) {
    if (!interactive) {
      $("#download-setup").hidden = false;
      status.textContent = "Could not check download tools.";
    } else status.textContent = previousStatus;
    if (installing) {
      try {
        showDownloadTools(await request("setup_status"));
      } catch {
        // Keep the last known tools if the engine can't recheck them.
      }
    }
    if ($("#download-setup").hidden) notify(error.message ?? String(error), true);
    else {
      failure.textContent = error.message ?? String(error);
      failure.hidden = false;
    }
  } finally {
    check.disabled = install.disabled = guide.disabled = false;
  }
}

$("#setup-check").addEventListener("click", () => checkDownloadTools("setup_status", true));
$("#setup-install").addEventListener("click", () => checkDownloadTools("setup_install", true));
$("#setup-guide").addEventListener("click", async () => {
  try {
    await request("setup_guide");
  } catch (error) {
    const failure = $("#download-setup-error");
    failure.textContent = error.message ?? String(error);
    failure.hidden = false;
  }
});

async function changeDownloadEngine(operation) {
  const update = $("#update-ytdlp");
  const reset = $("#reset-ytdlp");
  const status = $("#download-engine-status");
  update.disabled = reset.disabled = true;
  status.textContent = operation === "ytdlp_update" ? "Checking for a verified yt-dlp update…" : "Switching to bundled yt-dlp…";
  try {
    const result = await request(operation);
    if (operation === "ytdlp_reset") status.textContent = `Using bundled yt-dlp ${result.version}.`;
    else if (result.status === "updated") status.textContent = `Updated to yt-dlp ${result.version}.`;
    else status.textContent = `yt-dlp ${result.version} is current.`;
  } catch (error) {
    status.textContent = error.message ?? String(error);
  } finally {
    update.disabled = reset.disabled = false;
  }
}

$("#update-ytdlp").addEventListener("click", () => changeDownloadEngine("ytdlp_update"));
$("#reset-ytdlp").addEventListener("click", () => changeDownloadEngine("ytdlp_reset"));
checkDownloadTools();
