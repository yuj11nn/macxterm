import Foundation
import Testing
@testable import MacXterm

@Suite struct QuickConnectTests {
    @Test func plainAddress() throws {
        let s = try #require(Session.parse(quick: "root@example.com:2222"))
        #expect(s.user == "root" && s.host == "example.com" && s.port == 2222)
        #expect(Session.parse(quick: "ssh://deploy@example.com:22/")?.host == "example.com")
        #expect(Session.parse(quick: "example.com")?.port == 22)
    }

    @Test func ipv6() throws {
        let s = try #require(Session.parse(quick: "root@[::1]:2222"))
        #expect(s.host == "::1" && s.port == 2222)
        #expect(Session.parse(quick: "fe80::1")?.host == "fe80::1")
    }

    @Test func fullCommand() throws {
        let s = try #require(Session.parse(quick: "ssh -p 2222 -i ~/.ssh/key -J bastion -o Compression=yes root@host", allowOptions: true))
        #expect(s.port == 2222 && s.keyPath == "~/.ssh/key" && s.authType == .key)
        #expect(s.extraSSHArgs == "-J bastion -o Compression=yes")
    }

    @Test(arguments: ["", "host:99999", "host:abc", "-oProxyCommand=id", "a b", "root@-host", "user@host -oProxyCommand=id"])
    func rejects(_ input: String) { #expect(Session.parse(quick: input) == nil) }
}

@Suite struct CommandBuilderTests {
    @Test func quoting() {
        #expect(SSHCommandBuilder.quote("it's $(id)") == #"'it'\''s $(id)'"#)
        #expect(SSHCommandBuilder.quotePath("~/my dir") == #""$HOME"/'my dir'"#)
    }

    @Test func remoteSourceEscapesGlob() {
        let s = Session(name: "", host: "h", user: "u")
        #expect(SSHCommandBuilder.remoteSource(s, "/a/b[1]*.txt") == #"u@h:/a/b\[1\]\*.txt"#)
    }

    @Test func onlyConnectionOptionsReachScp() {
        let s = Session(name: "", host: "h", extraSSHArgs: "-A -L 80:x:80 -J bastion -l bob -o RemoteForward=1 -o Compression=yes")
        #expect(SSHCommandBuilder.connectionArgs(s) == ["-J", "bastion", "-o", "User=bob", "-o", "Compression=yes"])
    }

    @Test func argsRoundTrip() {
        let args = ["-o", "ProxyCommand=nc %h 22", "", "a\"b", "it's"]
        #expect(SSHCommandBuilder.splitArgs(SSHCommandBuilder.joinArgs(args)) == args)
    }
}

@Suite struct AskpassTests {
    private func kind(_ prompt: String, host: String = "prod", real: String? = nil) -> Keychain.Kind? {
        Askpass.secretKind(prompt, sessionHost: host) { _ in real }
    }

    @Test func ownHostGetsPassword() {
        #expect(kind("root@prod's password: ") == .password)
        #expect(kind("(root@prod) Password: ") == .password)
        #expect(kind("root@10.0.0.1's password: ", real: "10.0.0.1") == .password)
        #expect(kind("Enter passphrase for key '/k': ") == .passphrase)
    }

    @Test func othersDoNot() {
        #expect(kind("root@bastion's password: ") == nil)
        #expect(kind("(root@prod) Verification code: ") == nil)
        #expect(kind("One-time password (OATH) for `root': ") == nil)
    }
}

@Suite struct ServerOutputTests {
    @Test func listeningPorts() {
        let ports = TunnelManager.parsePorts("""
        LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("nginx",pid=1,fd=6))
        LISTEN 0 511 [::]:80 [::]:* users:(("nginx",pid=1,fd=7))
        LISTEN 0 200 127.0.0.1:5432 0.0.0.0:*
        tcp 0 0 127.0.0.1:6379 0.0.0.0:* LISTEN
        """)
        #expect(ports.map(\.port) == [80, 5432, 6379])
        #expect(ports.map(\.title) == ["nginx", "PostgreSQL", "Redis"])
    }

    @Test func networkSkipsVirtualInterfaces() throws {
        let line = { (n: String, v: Int) in "\(n): \(v) 0 0 0 0 0 0 0 \(v) 0 0 0 0 0 0 0" }
        let text = "cpu 1 1 1 1 1\n---\n---\n---\n---\n" + [line("lo", 5), line("eth0", 100), line("docker0", 40), line("wg0", 7)].joined(separator: "\n") + "\n---\n2\n---\nhost"
        let r = try #require(StatsParser.parse(text))
        #expect(r.counters.rx == 100 && r.counters.tx == 100 && r.stats.cores == 2)
    }

    @Test func fileListing() throws {
        let f = try #require(FileItem.parseFind("f\tf\t12\t1700000000.5\t644\troot\ta\tb.txt", dir: "/x"))
        #expect(f.name == "a\tb.txt" && f.size == 12 && f.permString == "rw-r--r--")
    }
}
