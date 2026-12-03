"use strict";

const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const composer = $("#composer");
const profileEditor = $("#profile-editor");
const subscriptionForm = $("#subscription-form");
let snapshot = { jobs: [], media: [], profiles: [], subscriptions: [], worker_active: false, destination: "~/Movies" };
let lastSnapshot = "";
let refreshing = false;
let running = false;
let currentLog = null;

async function request(op, payload = {}) {
  const result = await window.webkit.messageHandlers.allonsy.postMessage({ op, ...payload });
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
  return path.split("/").pop() || path;
}

function compactPath(path) {
  return snapshot.home && path.startsWith(`${snapshot.home}/`) ? `~${path.slice(snapshot.home.length)}` : path;
}

function render() {
  const busy = running || snapshot.worker_active;
  const queued = snapshot.jobs.filter(({ job }) => job.status === "queued").length;
  $("#run-queue").disabled = busy || queued === 0;
  $("#run-due").disabled = busy || snapshot.subscriptions.length === 0;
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
  const jobs = [...snapshot.jobs].reverse().map(({ job, progress }) => {
    const output = mediaByJob.get(String(job.id)) ?? [];
    const source = job.sources[0] ?? `Job ${job.id}`;
    const title = output.length === 1 ? fileName(output[0].path) : source;
    const extra = job.sources.length > 1 ? ` · +${job.sources.length - 1} sources` : "";
    const destination = job.options.output_dir ? ` · ${compactPath(job.options.output_dir)}` : "";
    const item = row(title, `Job ${job.id}${extra}${destination}`);
    item.item.classList.add("queue-row");
    const statuses = { queued: "Queued", running: "Running", complete: "Complete", failed: "Failed" };
    const interrupted = job.status === "running" && !snapshot.worker_active;
    const jobStatus = interrupted ? "failed" : job.status;
    item.item.dataset.status = jobStatus;
    const status = interrupted ? "Interrupted" : progress == null ? statuses[jobStatus] : `Running · ${Math.round(progress)}%`;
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
      renderLibrary();
      goTo("library");
      search.focus();
    }, { key: `library-${job.id}` }));
    if (jobStatus !== "queued") item.actions.append(button("View log", () => showLog(job.id, { opening: true }), { key: `log-${job.id}` }));
    if (jobStatus === "failed") item.actions.append(button("Retry", () => run("retry", { id: job.id }), { disabled: busy, key: `retry-${job.id}` }));
    if (jobStatus !== "running") item.actions.append(button("Remove", () => command("remove", { id: job.id }), { key: `remove-${job.id}` }));
    return item.item;
  });
  rows("#jobs", jobs, "Your queue is empty. Add a source above or use allonsy queue add in the terminal.");

  const profiles = snapshot.profiles.map(profile => {
    const detail = [profile.options.audio_format || profile.options.container, profile.options.format, profile.options.output_dir && compactPath(profile.options.output_dir)].filter(Boolean).join(" · ");
    const item = row(profile.name, detail || "Default download settings");
    item.actions.append(button("Edit profile", () => editProfile(profile), { key: `edit-${profile.name}` }),
      button("Remove", () => command("profile_remove", { name: profile.name }, "Profile removed."), { key: `remove-profile-${profile.name}` }));
    return item.item;
  });
  rows("#profile-list", profiles, "Save a profile to reuse your download settings.");

  const subscriptions = snapshot.subscriptions.map(subscription => {
    const next = subscription.next_due > 0 ? ` · Next check ${new Date(subscription.next_due * 1000).toLocaleString()}` : " · Ready to check";
    const label = `${subscription.source} · Every ${subscription.every_hours}h${next}`;
    const item = row(subscription.name, label);
    item.actions.append(button("Check now", () => run("subscription_run", { name: subscription.name }), { disabled: busy, key: `check-${subscription.name}` }),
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
    select.replaceChildren(new Option("Default", ""), ...names.map(name => new Option(name, name)));
    if (names.includes(selected)) select.value = selected;
  }
}

function renderLibrary() {
  const query = $("#search").value.trim().toLocaleLowerCase();
  const files = [...snapshot.media].reverse().filter(file => file.path.toLocaleLowerCase().includes(query));
  rows("#media", files.map(file => {
    const item = row(fileName(file.path), compactPath(file.path));
    item.actions.append(button("Open file", () => command("open", { id: file.id }), { key: `media-${file.id}` }),
      button("Show in Finder", () => command("reveal", { id: file.id }), { key: `reveal-${file.id}` }));
    return item.item;
  }), query ? "No files match this search." : "Completed downloads will appear here.");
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
    else if (field.value.trim()) values[key] = key === "section" ? `*${field.value.trim().replace(/^\*/, "")}` : field.value.trim();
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
  name.readOnly = Boolean(profile);
  $("#profile-editor-title").textContent = profile ? `Edit ${profile.name}` : "New profile";
  showDestination(profileEditor, options.output_dir ?? "");
  for (const field of $$("[data-option]", profileEditor)) {
    const value = options[field.dataset.option];
    if (field.type === "checkbox") field.checked = Boolean(value);
    else if (field.dataset.option === "section") field.value = (value ?? "").replace(/^\*/, "");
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
function closeInspection() {
  $("#inspection").hidden = true;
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

for (const control of $$("[data-page]")) control.addEventListener("click", () => goTo(control.dataset.page));
$("#search").addEventListener("input", renderLibrary);
$("#source").addEventListener("input", () => {
  if (inspectedSource && $("#source").value.trim() !== inspectedSource) {
    $("#inspection").hidden = true;
    if (!$("#selected-format").hidden) {
      $("[data-option=format]", composer).value = "";
      audioExtraction.value = "inherit";
    }
    $("#selected-format").hidden = true;
    inspectedSource = "";
  }
});
$("[data-option=format]", composer).addEventListener("input", () => { $("#selected-format").hidden = true; });
$("#inspect").addEventListener("click", async () => {
  const source = $("#source").value.trim();
  if (!source) return $("#source").reportValidity();
  $("#inspect").disabled = true;
  $("#inspect").textContent = "Inspecting…";
  notify();
  try {
    const media = await request("inspect", { source });
    if ($("#source").value.trim() !== source) return;
    inspectedSource = source;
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
    $("#inspect").disabled = false;
    $("#inspect").textContent = "Inspect formats";
  }
});
$("#close-inspection").addEventListener("click", closeInspection);
composer.addEventListener("submit", async event => {
  event.preventDefault();
  const source = composer.elements.namedItem("source");
  const submit = $("[type=submit]", composer);
  const payload = { source: source.value, profile: composer.elements.namedItem("profile").value || null, options: getOptions(composer) };
  if (audioExtraction.value === "") payload.disable_audio_extraction = true;
  submit.disabled = true;
  if (await command("enqueue", payload, "Added to queue.")) {
    source.value = "";
    source.dispatchEvent(new Event("input"));
    source.focus();
  }
  submit.disabled = false;
});
$("#run-queue").addEventListener("click", () => run("run", {}));
$("#refresh-log").addEventListener("click", () => showLog(currentLog));
$("#close-log").addEventListener("click", () => {
  const opener = rowControl($("#jobs"), `log-${currentLog}`) ?? $("#source");
  currentLog = null;
  $("#log").hidden = true;
  opener.focus();
});

$("#new-profile").addEventListener("click", () => editProfile());
$("#cancel-profile").addEventListener("click", closeProfileEditor);
profileEditor.addEventListener("submit", async event => {
  event.preventDefault();
  const submit = $("[type=submit]", profileEditor);
  const name = profileEditor.dataset.profileName ?? profileEditor.elements.namedItem("name").value.trim();
  if (!name && profileEditor.dataset.profileName === undefined) return notify("Enter a name.", true);
  submit.disabled = true;
  if (await command("profile_save", { name, options: getOptions(profileEditor) }, "Profile saved.")) closeProfileEditor();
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

render();
refresh();
window.setInterval(refresh, 1500);
