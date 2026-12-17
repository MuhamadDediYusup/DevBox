import Foundation
import DevBoxCore

guard CommandLine.arguments.count == 3,
      let http = Int(CommandLine.arguments[1]),
      let upstream = Int(CommandLine.arguments[2]) else {
    fputs("usage: tunnel-nginx-config <http-port> <upstream-port>\n", stderr)
    exit(1)
}
var settings = WebSettings(httpPort: http, httpsPort: http == 65535 ? 65534 : http + 1, dnsEnabled: false)
let path = "/tmp/devbox-tunnel-fixture"
let site = Site(name: "fixture", path: path, docroot: path, framework: .next,
                phpVersion: "", secured: false, tld: "test")
settings.nodeProjects[site.name] = NodeProjectRoute(path: path, port: upstream, instance: UUID().uuidString)
let result = NginxConfig.write(settings, sites: [site], phpVersions: [])
guard result.ok else { fputs("\(result.message)\n", stderr); exit(1) }
print(WebRuntime.nginxConf.path)
