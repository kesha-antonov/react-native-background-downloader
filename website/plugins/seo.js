// What search engines and AI answer engines read, kept in step with the docs.
// The same file is used by every react-native-* docs site of kesha-antonov.com.
//
// - llms-full.txt: the text of every page in one file, written at build from
//   the pages themselves, in sidebar order
// - parseFrontMatter: the date and the questions of a page, taken from its
//   text, for the structured data in src/components/PageData
// - checks that stop the build: a page without its own title or description, one
//   too long for a search result, one missing from static/llms.txt, a dead
//   link in static/llms.txt

const fs = require('node:fs/promises')
const path = require('node:path')

const TITLE_MAX = 65
const DESCRIPTION_MIN = 110
const DESCRIPTION_MAX = 160

// Dashes, curly and angle quotes, the ellipsis character, arrows, special
// spaces, the multiplication sign
const TYPOGRAPHY = /[\u00A0\u00AB\u00BB\u00D7\u2009\u2013\u2014\u2018-\u201F\u2026\u202F\u2190-\u21FF]/

const fenced = (line) => /^\s*(```|~~~)/.test(line)

/** Splits markdown into lines with a flag for those inside a code block. */
function linesOf (markdown) {
  let inside = false
  return markdown.split('\n').map((text) => {
    const fence = fenced(text)
    const code = inside || fence
    if (fence) inside = !inside
    return { text, code }
  })
}

/** Markdown to the plain text a reader sees. */
function plain (markdown) {
  return markdown
    .replace(/<!--[\s\S]*?-->/g, '')
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/<[^>]+>/g, '')
    .replace(/(\*\*|`)/g, '')
    .replace(/\s+/g, ' ')
    .trim()
}

/** The "### question" blocks of a "## Questions" section. */
function questionsIn (markdown) {
  const found = []
  let section = false
  let current = null
  for (const { text, code } of linesOf(markdown)) {
    const heading = !code && /^(#{1,6}) (.+?)(?:\s*\{#[^}]*\})?\s*$/.exec(text)
    if (heading) {
      if (heading[1].length <= 2) section = heading[2] === 'Questions'
      current = section && heading[1].length > 2 ? { question: plain(heading[2]), lines: [] } : null
      if (current) found.push(current)
      continue
    }
    if (current && !code) current.lines.push(text)
  }
  return found.map(({ question, lines }) => ({ question, answer: plain(lines.join('\n')) }))
}

/** "Updated 28.12.2026" in the text of a guide, as 2026-12-28. */
function updatedIn (markdown) {
  const m = /^Updated (\d{2})\.(\d{2})\.(\d{4})\b/m.exec(markdown)
  return m ? `${m[3]}-${m[2]}-${m[1]}` : undefined
}

/** For markdown.parseFrontMatter in docusaurus.config.js. */
async function parseFrontMatter (params) {
  const result = await params.defaultParseFrontMatter(params)
  const faq = questionsIn(result.content)
  const updated = updatedIn(result.content)
  if (faq.length) result.frontMatter.faq = faq
  if (updated) result.frontMatter.updated = updated
  return result
}

/** The body of a page as standalone markdown: whole links, no page markup. */
function standalone (markdown, permalinks, pageUrl, site) {
  return linesOf(markdown.replace(/^---\n[\s\S]*?\n---\n/, '').replace(/<!--[\s\S]*?-->\n?/g, ''))
    .map(({ text, code }) => {
      if (code) return text
      return text
        // Components of the site, such as an animation
        .replace(/<[A-Z][A-Za-z]*(\s[^>]*)?\/>/g, '')
        .replace(/\s*\{#[^}]*\}\s*$/, '')
        .replace(/\]\((?:\.\/)?((?:[\w-]+\/|\.\.\/)*[\w-]+)\.mdx?(#[^)]*)?\)/g, (match, file, hash = '') => {
          const url = permalinks.get(path.posix.basename(file))
          return url ? `](${url}${hash})` : match
        })
        .replace(/\]\((#[^)]*)\)/g, `](${pageUrl}$1)`)
        .replace(/\]\(\/(?!\/)([^)]*)\)/g, (_match, link) => `](${link ? `${site}/${link}` : site})`)
    })
    .join('\n')
    .replace(/\n{3,}/g, '\n\n')
    .trim()
}

/** Page ids in the order of the sidebar. */
function sidebarOrder (items) {
  return items.flatMap((item) => {
    if (item.type === 'doc' || item.type === 'ref') return [item.id]
    if (item.type !== 'category') return []
    return [...(item.link?.type === 'doc' ? [item.link.id] : []), ...sidebarOrder(item.items)]
  })
}

module.exports = function seo (context) {
  const { siteDir, siteConfig } = context
  const site = `${siteConfig.url}${siteConfig.baseUrl}`.replace(/\/$/, '')
  let pages = []

  return {
    name: 'seo',

    async allContentLoaded ({ allContent }) {
      const { docs, sidebars } = allContent['docusaurus-plugin-content-docs'].default.loadedVersions[0]
      const order = Object.values(sidebars).flatMap(sidebarOrder)
      const place = (doc) => (order.includes(doc.id) ? order.indexOf(doc.id) : order.length)
      pages = [...docs].sort((a, b) => place(a) - place(b)).map((doc) => ({
        file: doc.source.replace('@site/', ''),
        url: `${siteConfig.url}${doc.permalink}`.replace(/\/$/, ''),
        title: doc.title,
        searchTitle: doc.frontMatter.search_title ?? doc.frontMatter.head_title ?? `${doc.title} | ${siteConfig.title}`,
        description: doc.frontMatter.description,
        updated: doc.frontMatter.updated,
      }))
    },

    async postBuild ({ outDir }) {
      const problems = []
      const permalinks = new Map(pages.map((page) => [path.posix.basename(page.file).replace(/\.mdx?$/, ''), page.url]))
      const index = await fs.readFile(path.join(siteDir, 'static/llms.txt'), 'utf8')
      const linked = new Set([...index.matchAll(/\]\(([^)#\s]+)/g)].map((m) => m[1]))
      const seen = new Map()
      const parts = [
        `# ${siteConfig.title}`,
        `> ${siteConfig.tagline}`,
        `The whole documentation of ${site} in one file, made from the pages at every build. The short index is ${site}/llms.txt`,
      ]

      for (const page of pages) {
        const source = await fs.readFile(path.join(siteDir, page.file), 'utf8')
        const length = page.description?.length ?? 0

        if (page.searchTitle.length > TITLE_MAX) problems.push(`${page.file}: the title has ${page.searchTitle.length} characters, ${TITLE_MAX} fit: "${page.searchTitle}"`)
        if (length < DESCRIPTION_MIN || length > DESCRIPTION_MAX) problems.push(`${page.file}: the description has ${length} characters, it needs ${DESCRIPTION_MIN} to ${DESCRIPTION_MAX}`)
        for (const text of [page.searchTitle, page.description]) {
          if (seen.has(text)) problems.push(`${page.file}: the same title or description as ${seen.get(text)}`)
          seen.set(text, page.file)
        }
        if (!linked.has(page.url)) problems.push(`static/llms.txt has no link to ${page.url}`)
        const typed = page.updated ? source.split('\n') : []
        typed.forEach((line, i) => {
          if (TYPOGRAPHY.test(line)) problems.push(`${page.file}:${i + 1}: a character that is not on a keyboard: ${line.trim()}`)
        })

        parts.push('---', `# ${page.title}`, `Source: ${page.url}`, standalone(source, permalinks, page.url, site))
      }

      const own = new Set([...pages.map((page) => page.url), `${site}/llms-full.txt`])
      for (const url of [...linked].filter((link) => link === site || link.startsWith(`${site}/`)))
        if (!own.has(url)) problems.push(`static/llms.txt links to ${url}, which does not exist`)
      if (!linked.has(`${site}/llms-full.txt`)) problems.push('static/llms.txt has no link to llms-full.txt')

      if (problems.length) throw new Error(`Search checks failed:\n- ${problems.join('\n- ')}`)
      await fs.writeFile(path.join(outDir, 'llms-full.txt'), `${parts.join('\n\n')}\n`)
    },
  }
}

module.exports.parseFrontMatter = parseFrontMatter
