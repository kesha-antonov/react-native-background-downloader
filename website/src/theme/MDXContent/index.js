import React from 'react'
import MDXContent from '@theme-original/MDXContent'
import { useDoc } from '@docusaurus/plugin-content-docs/client'
import BackgroundDemo from '@site/src/components/BackgroundDemo'

// The intro page is generated from README.md, which can't hold a React
// component, so the overview animation is placed here, above its first section.
export default function MDXContentWrapper (props) {
  // By the page and not by the address: the root is served without a trailing
  // slash, where the browser and the built page would disagree.
  const isIntro = useDoc().frontMatter.slug === '/'
  return (
    <>
      {isIntro && <BackgroundDemo />}
      <MDXContent {...props} />
    </>
  )
}
