import React from 'react'
import Head from '@docusaurus/Head'
import { useDoc } from '@docusaurus/plugin-content-docs/client'
import useDocusaurusContext from '@docusaurus/useDocusaurusContext'

const AUTHOR = {
  '@type': 'Person',
  '@id': 'https://kesha-antonov.com/#person',
  name: 'Kesha Antonov',
  url: 'https://kesha-antonov.com/',
}

// Structured data of a page, made from its own text by plugins/seo.js: an
// article for a page with an "Updated" line, and its "Questions" section.
export default function PageData () {
  const { siteConfig } = useDocusaurusContext()
  const { frontMatter, metadata } = useDoc()
  const { updated, faq } = frontMatter
  const url = `${siteConfig.url}${metadata.permalink}`.replace(/\/$/, '')

  const article = updated && {
    '@context': 'https://schema.org',
    '@type': 'TechArticle',
    headline: metadata.title,
    description: metadata.description,
    dateModified: updated,
    inLanguage: 'en',
    mainEntityOfPage: url,
    image: `${siteConfig.url}${siteConfig.baseUrl}${siteConfig.themeConfig.image}`,
    author: AUTHOR,
    publisher: AUTHOR,
  }
  const questions = faq?.length > 0 && {
    '@context': 'https://schema.org',
    '@type': 'FAQPage',
    mainEntity: faq.map(({ question, answer }) => ({
      '@type': 'Question',
      name: question,
      acceptedAnswer: { '@type': 'Answer', text: answer },
    })),
  }

  return (
    <Head>
      {article && <script type="application/ld+json">{JSON.stringify(article)}</script>}
      {questions && <script type="application/ld+json">{JSON.stringify(questions)}</script>}
    </Head>
  )
}
