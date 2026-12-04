const platform = (navigator.userAgentData?.platform || navigator.platform).toLowerCase();
const mobile = navigator.userAgentData?.mobile || /android|ipad|iphone|ipod/i.test(navigator.userAgent) ||
  (platform.startsWith("mac") && navigator.maxTouchPoints > 1);
const platformPrefixes = { macos: "mac", windows: "win", linux: "linux" };
const downloads = document.querySelector(".download-platforms");
const current = !mobile && [...downloads.children].find(group => platform.startsWith(platformPrefixes[group.dataset.platform]));
if (current) {
  current.classList.add("preferred");
  downloads.prepend(current);
}
