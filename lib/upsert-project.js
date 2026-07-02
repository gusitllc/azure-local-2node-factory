// upsert-project.js — maintain the multi-project index for the Live Deployment Console.
// usage: node upsert-project.js <pagesDirWin> <slug> <patchJson>
// Merges {slug, ...patch, updated} into <pagesDir>/projects.json projects[] (upsert by slug).
const fs = require("fs"), path = require("path");
const dir = process.argv[2], slug = process.argv[3], patchStr = process.argv[4] || "{}";
const idx = path.join(dir, "projects.json");
let j = { projects: [], default: slug };
try { j = JSON.parse(fs.readFileSync(idx, "utf8")); } catch (e) {}
if (!Array.isArray(j.projects)) j.projects = [];
let patch = {};
try { patch = JSON.parse(patchStr); } catch (e) {}
let entry = j.projects.find(p => p.slug === slug);
if (!entry) { entry = { slug }; j.projects.push(entry); }
Object.assign(entry, patch, { slug, updated: new Date().toISOString().replace("T", " ").slice(0, 19) + "Z" });
if (!j.default) j.default = slug;
j.projects.sort((a, b) => String(a.name || a.slug).localeCompare(String(b.name || b.slug)));
fs.writeFileSync(idx, JSON.stringify(j, null, 1));
console.log("[projects] upserted " + slug + " (" + j.projects.length + " total)");