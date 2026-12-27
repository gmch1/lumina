import { Component } from 'react'
import '../styles.css'

// Keep a usable recovery action even when a browser extension or a malformed
// media record interrupts rendering. Do not log paths or session data.
export default class App extends Component {
  state = { failed: false }
  static getDerivedStateFromError() {
    return { failed: true }
  }
  render() {
    if (this.state.failed)
      return (
        <main className="empty">
          页面加载异常，请重新连接。
          <button className="btn-primary" onClick={() => location.reload()}>
            重新连接
          </button>
        </main>
      )
    const { Component: Page, pageProps } = this.props
    return <Page {...pageProps} />
  }
}
