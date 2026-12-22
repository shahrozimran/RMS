'use client'

export default function OperationsError({ reset }: { reset: () => void }) {
  return <section className="panel operations-section" role="alert"><h1>System status is unavailable</h1>
    <p>We could not read the current status. Please try again. Your saved restaurant records have not been changed.</p>
    <button className="btn btn-secondary" onClick={reset}>Try again</button></section>
}
