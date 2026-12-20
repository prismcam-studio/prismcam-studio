(function () {
  // Automatically resolve the active GitHub repository whether hosted on:
  //   - https://prismcam-studio.github.io
  //   - https://ai-mickyj.github.io/prismcam-studio
  //   - local file preview
  var host = window.location.hostname.toLowerCase();
  var pathParts = window.location.pathname.split("/").filter(Boolean);

  var owner = "prismcam-studio";
  var repo = "prismcam-studio";

  if (host.endsWith(".github.io")) {
    var hostOwner = host.replace(".github.io", "");
    if (hostOwner === "prismcam-studio") {
      owner = "prismcam-studio";
      repo = "prismcam-studio";
    } else if (hostOwner) {
      owner = hostOwner;
      if (pathParts.length > 0) {
        repo = pathParts[0];
      }
    }
  }

  var repoURL = "https://github.com/" + owner + "/" + repo;
  var releasesURL = repoURL + "/releases";

  var linkMap = {
    "nav-github": repoURL,
    "source-btn": repoURL,
    "download-btn": releasesURL,
    "footer-repo": repoURL,
    "footer-releases": releasesURL,
    "footer-issues": repoURL + "/issues",
    "footer-license": repoURL + "/blob/main/LICENSE"
  };

  Object.keys(linkMap).forEach(function (id) {
    var el = document.getElementById(id);
    if (el) el.href = linkMap[id];
  });

  // Copy Homebrew command button
  var copyBtn = document.getElementById("copy-brew-btn");
  var brewCmd = document.getElementById("brew-cmd");
  if (copyBtn && brewCmd) {
    copyBtn.addEventListener("click", function () {
      var text = brewCmd.textContent || "";
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).then(function () {
          copyBtn.textContent = "Copied!";
          setTimeout(function () {
            copyBtn.textContent = "Copy";
          }, 1800);
        });
      }
    });
  }

  // Query GitHub Releases API to wire direct DMG download & version badge
  fetch("https://api.github.com/repos/" + owner + "/" + repo + "/releases/latest", {
    headers: { Accept: "application/vnd.github+json" }
  })
    .then(function (res) {
      if (!res.ok) throw new Error("No public release yet");
      return res.json();
    })
    .then(function (release) {
      var dmgAsset = (release.assets || []).find(function (a) {
        return a.name && a.name.toLowerCase().endsWith(".dmg");
      });
      var checksumAsset = (release.assets || []).find(function (a) {
        return a.name && a.name.toLowerCase().includes("sha256");
      });
      var tag = release.tag_name || "";
      var downloadBtn = document.getElementById("download-btn");
      var downloadLabel = document.getElementById("download-label");
      var downloadMeta = document.getElementById("download-meta");
      var checksumWrap = document.getElementById("checksum-link-wrap");
      var checksumLink = document.getElementById("checksum-link");

      if (dmgAsset && downloadBtn && downloadLabel && downloadMeta) {
        var sizeMB = (dmgAsset.size / (1024 * 1024)).toFixed(1);
        downloadBtn.href = dmgAsset.browser_download_url;
        downloadLabel.textContent = "Download PrismCam Studio " + tag;
        downloadMeta.textContent = "Apple Silicon DMG · " + sizeMB + " MB · Free Forever";
      } else if (tag && downloadLabel) {
        downloadLabel.textContent = "View Release " + tag;
      }

      if (checksumAsset && checksumWrap && checksumLink) {
        checksumLink.href = checksumAsset.browser_download_url;
        checksumWrap.style.display = "inline";
      }
    })
    .catch(function () {
      // Graceful fallback keeps the Releases link active cleanly
    });
})();
