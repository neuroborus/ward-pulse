# WardPulse

<a href="https://play.google.com/store/apps/details?id=app.wardpulse"><img src="docs/assets/google-play-button.png" width="780" alt="Get WardPulse on Google Play"></a><br>
<sub>Google Play and the Google Play logo are trademarks of Google LLC.</sub>

See your AI plan capacity, purchased balances and API spend on Android. WardPulse brings
reporting from OpenAI, Anthropic and Cursor into one phone dashboard, with an optional
Wear OS summary, watch face and home-screen widget.

> [!CAUTION]
> Claude plan sign-in and monitoring are paused. Anthropic's policy restricts third-party apps
> from using Claude plan credentials.

[![User Guide](docs/assets/user-guide-button.png)](https://neuroborus.github.io/ward-pulse/)

Gallery screenshots show demo usage data.

<table width="100%">
  <tr>
    <td width="50%" rowspan="2" align="center">
      <a href="docs/assets/phone-dashboard-overview-light.png#gh-light-mode-only"><img src="docs/assets/phone-dashboard-overview-light.png#gh-light-mode-only" width="216" alt="WardPulse phone Dashboard showing demo usage data in the light theme."></a>
      <a href="docs/assets/phone-dashboard-overview-dark.png#gh-dark-mode-only"><img src="docs/assets/phone-dashboard-overview-dark.png#gh-dark-mode-only" width="216" alt="WardPulse phone Dashboard showing demo usage data in the dark theme."></a><br>
      <strong>Phone Dashboard · Usage overview</strong>
    </td>
    <td width="50%" align="center">
      <a href="docs/assets/wear-glance-overview.png"><img src="docs/assets/wear-glance-overview.png" width="200" alt="WardPulse Watch Glance showing selected plan capacity and purchased credits."></a><br>
      <strong>Watch Glance · Selected plan capacity and purchased credits</strong>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <a href="docs/assets/wear-watch-face.png"><img src="docs/assets/wear-watch-face.png" width="200" alt="WardPulse watch face showing remaining-capacity rings, time and upper cells."></a><br>
      <strong>WardPulse face · Capacity rings, time and upper cells</strong>
    </td>
  </tr>
</table>

## Start using WardPulse

Sign-in and fresh reporting need internet access. The watch face requires Wear OS 5 or later;
the phone can be used on its own. Plan connections are experimental.

- [Getting started](docs/product/user-guide/GETTING_STARTED.md)
- [Connect providers](docs/product/user-guide/PROVIDERS.md)
- [Read the Dashboard](docs/product/user-guide/DASHBOARD.md)
- [Watch and watch face](docs/product/user-guide/WATCH.md)
- [Home widget](docs/product/user-guide/WIDGET.md)
- [Sync and notifications](docs/product/user-guide/SYNC.md)
- [Settings and privacy](docs/product/user-guide/SETTINGS.md)
- [Troubleshooting](docs/product/user-guide/TROUBLESHOOTING.md)

WardPulse stores your credentials encrypted on the phone and uses them directly with their
provider. The watch receives a compact summary without credentials. There is no WardPulse
application server or developer usage telemetry. Read the [privacy policy](docs/product/PRIVACY_POLICY.md).

## License

WardPulse source code and documentation are licensed under [Apache-2.0](LICENSE) unless
otherwise stated. The license does not grant rights to the WardPulse name, logo or other
product branding; see [Trademark rules](TRADEMARKS.md).

Contributing: see the [project documentation for contributors](docs/README.md).
