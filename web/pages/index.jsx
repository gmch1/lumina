import Head from 'next/head'
import { useEffect, useState } from 'react'
import Cinema from '../src/Cinema'
export default function Page() {
  const [mounted, setMounted] = useState(false)
  useEffect(() => setMounted(true), [])
  return (
    <>
      <Head>
        <title>Lumina · 局域网影音中心</title>
        <meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover" />
      </Head>
      {mounted && <Cinema />}
    </>
  )
}
