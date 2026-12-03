"use strict";

const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const composer = $("#composer");
const sourceField = $("#source");
const profileEditor = $("#profile-editor");
const subscriptionForm = $("#subscription-form");
const detailsEditor = $("#library-details-editor");
const sizeFormat = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 });
let snapshot = { jobs: [], media: [], profiles: [], subscriptions: [], worker_active: false, destination: "~/Movies" };
let lastSnapshot = "";
let refreshing = false;
let running = false;
let currentLog = null;
let pendingLinks = [];
let converting = false;
let nextAutomaticCheck = 0;
let editingFile = null;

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

async function refresh() {
  if (refreshing) return;
  refreshing = true;
  try {
    const data = await request("snapshot");
    const serialized = JSON.stringify(data);
    if (serialized !== lastSnapshot) {
      lastSnapshot = serialized;
      snapshot = data;
      render();
    }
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
  fillProfiles();

  const mediaByJob = new Map();
  for (const file of snapshot.media) {
    const key = String(file.job_id);
    if (!mediaByJob.has(key)) mediaByJob.set(key, []);
    mediaByJob.get(key).push(file);
  }
  const order = $("#queue-order").value;
  const orderedJobs = [...snapshot.jobs];
  if (order === "newest") orderedJobs.reverse();
  if (order === "status") {
    const rank = ["running", "queued", "paused", "failed", "complete", "cancelled"];
    orderedJobs.sort((left, right) => rank.indexOf(left.job.status) - rank.indexOf(right.job.status));
  }
  const jobs = orderedJobs.map(({ job, progress, playlist_position }) => {
    const output = mediaByJob.get(String(job.id)) ?? [];
    const source = job.sources[0] ?? `Job ${job.id}`;
    const title = output.length === 1 ? fileName(output[0].path) : source;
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

  const subscriptions = snapshot.subscriptions.map(subscription => {
    const next = subscription.enabled === false ? " · Checks paused" : subscription.next_due > 0
      ? ` · Next check ${new Date(subscription.next_due * 1000).toLocaleString()}` : " · Ready to check";
    const label = `${subscription.source} · Every ${subscription.every_hours}h${next}`;
    const item = row(subscription.name, label);
    item.actions.append(button("Check now", () => run("subscription_run", { name: subscription.name }), { disabled: busy || subscription.enabled === false, key: `check-${subscription.name}` }),
      button(subscription.enabled === false ? "Enable checks" : "Pause checks", () => command("subscription_active", {
        name: subscription.name, enabled: subscription.enabled === false,
      }), { key: `active-${subscription.name}` }),
      button("Remove", () => command("subscription_remove", { name: subscription.name }, "Subscription removed."), { key: `remove-sub-${subscription.name}` }));
    return item.item;
  });
  rows("#subscription-list", subscriptions, "No subscription sources yet.");
  renderLibrary();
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
  const groupByFolder = $("#library-group").value === "folder";
  const groups = new Map();
  for (const file of files) {
    const folder = groupByFolder ? file.path.slice(0, Math.max(file.path.lastIndexOf("/"), file.path.lastIndexOf("\\"))) : "";
    if (!groups.has(folder)) groups.set(folder, []);
    groups.get(folder).push(file);
  }
  const sizes = files.filter(file => typeof file.bytes === "number");
  const indexedSize = sizes.length ? sizeFormat.format(sizes.reduce((sum, file) => sum + file.bytes, 0) / 1_000_000) + " MB indexed" : "";
  $("#library-summary").textContent = [files.length ? files.length + (files.length === 1 ? " file" : " files") : "", indexedSize].filter(Boolean).join(" · ");
  const items = [...groups.entries()].flatMap(([folder, group]) => {
    const heading = folder ? [element("h3", "library-group", compactPath(folder))] : [];
    return [...heading, ...group.map(renderFile)];
  });
  rows("#media", items, query ? "No files match this search." : favorites ? "No favorites yet." : "Completed downloads and imported files will appear here.");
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
  item.actions.append(button("Open file", () => command("open", { id: file.id }), { key: `media-${file.id}` }),
    button("Convert file", () => convertFile(file), { disabled: converting, key: `convert-${file.id}` }),
    button(!snapshot.platform || snapshot.platform === "macos" ? "Show in Finder" : "Show in folder", () => command("reveal", { id: file.id }), { key: `reveal-${file.id}` }),
    button("Details", () => editDetails(file), { key: `tags-${file.id}` }), favorite);
  return item.item;
}

function editDetails(file) {
  editingFile = file;
  const input = detailsEditor.elements.namedItem("tags");
  $("#library-details-title").textContent = fileName(file.path);
  input.value = (file.tags ?? []).join(", ");
  detailsEditor.elements.namedItem("notes").value = file.notes ?? "";
  detailsEditor.hidden = false;
  input.focus();
}

function closeDetails() {
  detailsEditor.hidden = true;
  rowControl($("#media"), `tags-${editingFile?.id}`)?.focus();
  editingFile = null;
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
  for (const view of $$(".page")) view.hidden = view.id !== page;
  for (const control of $$("[data-page]")) {
    const active = control.dataset.page === page;
    control.classList.toggle("active", active);
    if (active) control.setAttribute("aria-current", "page");
    else control.removeAttribute("aria-current");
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
$("#library-group").addEventListener("change", renderLibrary);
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
    const output = await request("save_file", { name: "allonsy-backup.json" });
    if (output) await command("backup_save", { output }, "Backup saved.");
  } catch (error) {
    notify(error.message ?? String(error), true);
  }
});
$("#backup-restore").addEventListener("click", async () => {
  try {
    const source = await request("choose_file");
    if (source) await command("backup_restore", { source }, "Backup entries added.");
  } catch (error) {
    notify(error.message ?? String(error), true);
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

render();
checkForUpdates();
window.setInterval(checkForUpdates, 1500);
