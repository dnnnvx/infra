Docs space configuration. Managed in git (infra: apps/silverbullet/docs-space/Config.md) and mounted here read-only: edit it there.

```space-lua
-- priority: 100
-- Every top-level folder is one synced repo; its landing page is the first of
-- docs.homes that exists, directly in the folder or in its docs/ (artifluxync keeps
-- repo paths, so infra's docs/ lands in infra/docs/), else its first page in name order.
docs = docs or {}
docs.homes = { "index", "README", "SUMMARY", "introduction", "overview" }
-- top-level folders that aren't repos (SilverBullet's own pages, repo metadata)
docs.exclude = { Library = true, Repositories = true }
docs.prefixes = { "", "docs/" }

function docs.home(repo, pages)
  local names = {}
  for _, p in ipairs(pages) do names[p.name] = true end
  for _, prefix in ipairs(docs.prefixes) do
    for _, h in ipairs(docs.homes) do
      local name = repo .. "/" .. prefix .. h
      if names[name] then return name end
    end
  end
  local first
  for _, p in ipairs(pages) do
    if not first or p.name < first then first = p.name end
  end
  return first
end

-- One entry per synced repo: its pages, landing page, and the #repo object
-- in Repositories/<repo> (url, branch), static in git (docs-space/repositories/<repo>.md).
function docs.repos()
  local meta = {}
  for _, m in ipairs(query[[from m = index.tag "repo" select m]]) do
    if m.repo then meta[m.repo] = m end
  end
  local groups = query[[
    from p = index.pages()
    where p.name:find("/", 1, true)
    group by p.name:match("^[^/]+")
    select { repo = key, pages = group }
    order by repo
  ]]
  local repos = {}
  for _, g in ipairs(groups) do
    if not docs.exclude[g.repo] then
      table.insert(repos, {
        name = g.repo,
        home = docs.home(g.repo, g.pages),
        pages = g.pages,
        meta = meta[g.repo] or {},
      })
    end
  end
  return repos
end

-- A page's description: its frontmatter description, else its first paragraph.
function docs.summary(ref)
  local ok, text = pcall(space.readPage, ref)
  if not ok or not text then return nil end
  local extracted = index.extractFrontmatter(text, {
    removeFrontMatterSection = true,
    removeTags = true,
  })
  local fm = extracted.frontmatter or {}
  if fm.description then return fm.description end
  local fence = string.rep("`", 3)
  for _, line in ipairs(string.split(extracted.text, "\n")) do
    local t = string.trim(line)
    if t ~= "" and not t:startsWith("#") and not t:startsWith("$" .. "{")
      and not t:startsWith(fence) and not t:startsWith(">")
      and not t:startsWith("-") and not t:startsWith("*") then
      return t
    end
  end
end

local function plural(n, word)
  return n .. " " .. word .. (n == 1 and "" or "s")
end

function docs.card(r)
  local m = r.meta
  local footer = { class = "docs-card-footer", dom.span { plural(#r.pages, "page") } }
  if m.commit then
    table.insert(footer, dom.span { class = "docs-card-commit", m.commit:sub(1, 7) })
  end
  if m.date then table.insert(footer, dom.span { m.date }) end
  if m.url then
    table.insert(footer, dom.a {
      class = "docs-card-link", href = m.url, target = "_blank", rel = "noopener",
      "Source ↗",
    })
  end
  return dom.div {
    class = "docs-card",
    dom.div {
      class = "docs-card-body",
      onclick = function() editor.navigate(r.home) end,
      dom.div { class = "docs-card-title", r.name },
      dom.div { class = "docs-card-desc", docs.summary(r.home) or "" },
      m.subject and dom.div { class = "docs-card-subject", "Latest: " .. m.subject } or nil,
    },
    dom.div(footer),
  }
end

-- Front page: one card per synced repo.
function docs.repoCards()
  local cards = {}
  for _, r in ipairs(docs.repos()) do table.insert(cards, docs.card(r)) end
  if #cards == 0 then return "_No repositories synced yet._" end
  return widget.htmlBlock(dom.div { class = "docs-cards", table.unpack(cards) })
end

-- Repository pages (Repositories/<repo>) get an icon and render their
-- frontmatter as the same card instead of raw YAML.
tag.define {
  name = "repo",
  icon = "git-branch",
  renderFrontmatter = function(pageMeta)
    for _, r in ipairs(docs.repos()) do
      if r.name == pageMeta.repo then
        return widget.htmlBlock(dom.div { class = "docs-cards", docs.card(r) })
      end
    end
  end,
}
```

# Sidebar
An mdbook-style table of contents, generated from the synced repos: one section per repo (opening it shows the repo's landing page), its pages titled by their first heading.

```space-lua
local function pretty(segment)
  local s = segment:gsub("[-_]+", " ")
  return s:sub(1, 1):upper() .. s:sub(2)
end

view.define {
  name = "docs.navigate",
  title = "Contents",
  command = "Navigate: Documentation",
  dock = "lhs",
  supportedDocks = { "lhs", "rhs", "modal" },
  followEditor = true,
  placeholder = "Filter pages...",
  refreshOn = { "index" },
  source = function()
    local titles = {}
    for _, h in ipairs(query[[from h = index.headers() where h.level == 1 select h]]) do
      if not titles[h.page] then titles[h.page] = h.name end
    end
    local rows = { { name = "Home", ref = "index", icon = "house" } }
    for _, r in ipairs(docs.repos()) do
      table.insert(rows, { name = r.name, ref = r.home, icon = "book", hasChildren = #r.pages > 1 })
      local children = {}
      for _, p in ipairs(r.pages) do
        if p.name ~= r.home then
          local parts = string.split(p.name, "/")
          for i = 2, #parts - 1 do parts[i] = pretty(parts[i]) end
          local title = titles[p.name] or pretty(parts[#parts])
          parts[#parts] = title:gsub("/", "-")
          table.insert(children, { name = table.concat(parts, "/"), ref = p.name, icon = "file-text" })
        end
      end
      table.sort(children, function(a, b) return a.name:lower() < b.name:lower() end)
      for _, c in ipairs(children) do table.insert(rows, c) end
    end
    return rows
  end,
  presentation = {
    mode = "tree",
    foldersFirst = false,
    limit = 1000,
    row = {
      icon = function(o)
        if o.isFolder and not o.ref then return "folder" end
        return o.icon or "file-text"
      end,
    },
  },
  onSelect = function(o)
    if o.ref then editor.navigate(o.ref) end
    if o.hasChildren then return "navigator:expand" end
  end,
}

config.set("view.defaults", {
  ["docs.navigate"] = { open = true, width = 260 },
})
```

# Cards
Only the cards are styled, with the theme's own colours, so they follow light and dark mode.

```space-style
.docs-cards {
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(230px, 1fr));
  gap: 16px;
  margin: 8px 0 16px;
  font-family: var(--ui-font);
  line-height: 1.5;
}
.docs-card {
  display: flex;
  flex-direction: column;
  border: 1px solid var(--ui-surface-border-color);
  border-radius: 8px;
  background: var(--root-background-color);
  transition: border-color 0.15s ease, box-shadow 0.15s ease;
}
.docs-card:hover {
  border-color: var(--ui-accent-color);
  box-shadow: 0 4px 14px rgba(0, 0, 0, 0.06);
}
.docs-card-body {
  flex: 1;
  padding: 16px 18px 12px;
  cursor: pointer;
}
.docs-card-title {
  font-size: 1.05em;
  font-weight: 600;
  color: var(--editor-heading-color);
  margin-bottom: 6px;
}
.docs-card-title::after {
  content: " →";
  color: var(--subtle-color);
  transition: margin-left 0.15s ease;
}
.docs-card:hover .docs-card-title::after {
  color: var(--ui-accent-color);
}
.docs-card-desc,
.docs-card-subject {
  font-size: 0.9em;
  color: var(--subtle-color);
}
.docs-card-desc p,
.docs-card-subject p {
  margin: 0;
}
.docs-card-subject {
  margin-top: 8px;
  font-style: italic;
}
.docs-card-footer {
  display: flex;
  flex-wrap: wrap;
  gap: 4px 12px;
  padding: 10px 18px;
  border-top: 1px solid var(--ui-surface-border-color);
  font-size: 0.8em;
  color: var(--subtle-color);
}
.docs-card-commit {
  font-family: ui-monospace, monospace;
}
.docs-card-link {
  margin-left: auto;
  color: var(--ui-accent-color) !important;
  text-decoration: none;
}
.docs-card-link:hover {
  text-decoration: underline;
}
```
