import React from 'react'
import { useLocation } from '@docusaurus/router'
import useBaseUrl from '@docusaurus/useBaseUrl'
import styles from './styles.module.css'

const SPONSOR = 'https://github.com/sponsors/kesha-antonov'
const TIERS = 'https://kesha-antonov.com/sponsor'

// Companies on the $500 tier and up, and Stream. Shown above the footer of the introduction page.
const SPONSORS = [
  {
    name: 'Stream',
    about: 'React Native Chat SDK',
    href: 'https://getstream.io/chat/sdk/react-native/?utm_source=docs&utm_medium=sponsor&utm_campaign=keshaantonov&utm_term=react-native-background-downloader',
    logo: 'https://raw.githubusercontent.com/kesha-antonov/react-native-chat/main/media/getstream-sponsor-logo.png',
  },
]

export default function Sponsors () {
  const trim = path => path.replace(/\/$/, '')
  const isIntro = trim(useLocation().pathname) === trim(useBaseUrl('/'))
  if (!isIntro) return null

  return (
    <aside className={styles.band} aria-label='Sponsors'>
      <div className={styles.inner}>
        <h2 className={styles.title}>Sponsors</h2>
        <ul className={styles.list}>
          {SPONSORS.map(({ name, about, href, logo }) => (
            <li key={name}>
              <a className={styles.sponsor} href={href} target='_blank' rel='sponsored noopener noreferrer'>
                <img src={logo} alt='' width={48} height={48} loading='lazy' />
                <span><strong>{name}</strong><br />{about}</span>
              </a>
            </li>
          ))}
        </ul>
        <p className={styles.note}>
          Does your app use this library? <a href={SPONSOR}>Become a sponsor</a> to keep it maintained, or see <a href={TIERS}>what companies get</a>.
        </p>
      </div>
    </aside>
  )
}
