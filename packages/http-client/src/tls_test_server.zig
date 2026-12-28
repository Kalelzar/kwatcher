// This file is part of the kwatcher project.
//
// Copyright (C) 2025-2026 Borislav Atanasov
//
// This program is free software: you can redistribute it and/or modify it
// under the terms of the GNU General Public License as published by the Free
// Software Foundation, version 3 of the License only.
//
// This program is distributed in the hope that it will be useful, but WITHOUT
// ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
// more details.
//
// You should have received a copy of the GNU General Public License along
// with this program. If not, see <https://www.gnu.org/licenses/>.

//! An HTTPS upstream for the transport's tests: std has a TLS client but no
//! server. TLS 1.3 only, one cipher suite, one certificate, and "ok" to every
//! request. It speaks just enough for std's client and checks nothing the
//! client sends: never use it outside tests.

const std = @import("std");
const tls = std.crypto.tls;

const Suite = tls.ApplicationCipherT(std.crypto.aead.aes_gcm.Aes128Gcm, std.crypto.hash.sha2.Sha256, 0);
const Aead = Suite.AEAD;
const Hash = Suite.Hash;
const Hkdf = Suite.Hkdf;
const Hmac = Suite.Hmac;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const X25519 = std.crypto.dh.X25519;

/// Self-signed for 127.0.0.1, valid throughout 2030 and at no other time.
pub const certificate_pem =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBqDCCAU6gAwIBAgIUJ7wAWO7rNOPGVBe7ZLqHLdX0LlswCgYIKoZIzj0EAwIw
    \\ITEfMB0GA1UEAwwWa3dhdGNoZXIgdGVzdCB1cHN0cmVhbTAeFw0zMDAxMDEwMDAw
    \\MDBaFw0zMDEyMzEyMzU5NTlaMCExHzAdBgNVBAMMFmt3YXRjaGVyIHRlc3QgdXBz
    \\dHJlYW0wWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQsphYzPYK6MRyTPwuBzhyb
    \\bgUmjM8jyQJpaPTMjyRkAvyeWO6AHKAQsBXCGfcx1tUzw5P4pKO7zSBKDMyNL/k9
    \\o2QwYjAdBgNVHQ4EFgQU+iuPHz0krtdhAK3Nvpx7iqTweFUwHwYDVR0jBBgwFoAU
    \\+iuPHz0krtdhAK3Nvpx7iqTweFUwDwYDVR0TAQH/BAUwAwEB/zAPBgNVHREECDAG
    \\hwR/AAABMAoGCCqGSM49BAMCA0gAMEUCIQDxmb3ULE5801RRCd54ZmkLFt+8wUhQ
    \\kIgai5KMGx7RjwIgZi77AiPfnRyaVLVuZtADokVvIv0gYvNt/8yPZSDAOng=
    \\-----END CERTIFICATE-----
    \\
;
const certificate_key = "db4d8c517205dcca082646b1471ac05ca7bf7e8582f542217dc70c8de113b799";

/// Unix seconds around the certificate's validity.
pub const before_validity = 1_893_369_600; // 2029-12-31
pub const within_validity = 1_906_502_400; // 2030-06-01
pub const after_validity = 1_927_411_200; // 2031-01-29

/// Serves each connection on a thread of its own until the client closes it.
pub const Server = struct {
    io: std.Io,
    listener: std.Io.net.Server,
    port: u16,
    accepting: std.Thread,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Connections whose handshake the client completed.
    handshakes: std.atomic.Value(usize) = .init(0),
    /// Lets a test act in the middle of a handshake.
    pauses: ?*Pauses = null,

    pub const Pauses = struct {
        /// Set once a client's hello has arrived.
        hello: std.Io.Event = .unset,
        /// The answer to the hello isn't sent before this is set.
        answer: std.Io.Event = .unset,
        /// Nothing after the hello is read before this is set.
        read: std.Io.Event = .unset,
    };

    const max_connections = 64;

    pub fn start(self: *Server, io: std.Io) !void {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.* = .{ .io = io, .listener = try addr.listen(io, .{ .reuse_address = true }), .port = undefined, .accepting = undefined };
        errdefer self.listener.deinit(io);
        self.port = self.listener.socket.address.getPort();
        self.accepting = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    /// Every client connection must be closed by now: this waits for them.
    pub fn stop(self: *Server) void {
        self.stopping.store(true, .release);
        // Wake `accept`.
        if (self.listener.socket.address.connect(self.io, .{ .mode = .stream })) |conn| conn.close(self.io) else |_| {}
        self.accepting.join();
        self.listener.deinit(self.io);
    }

    fn acceptLoop(self: *Server) void {
        var threads: [max_connections]std.Thread = undefined;
        var count: usize = 0;
        defer for (threads[0..count]) |thread| thread.join();
        while (count < threads.len) {
            const conn = self.listener.accept(self.io) catch return;
            if (self.stopping.load(.acquire)) return conn.close(self.io);
            threads[count] = std.Thread.spawn(.{}, serveConnection, .{ self, conn }) catch return conn.close(self.io);
            count += 1;
        }
    }

    /// A client that rejects the certificate just closes the connection, so
    /// a failure here is normal; tests look at what the client got.
    fn serveConnection(self: *Server, conn: std.Io.net.Stream) void {
        defer conn.close(self.io);
        self.serve(conn) catch {};
    }

    fn serve(self: *Server, conn: std.Io.net.Stream) !void {
        var in_buf: [tls.max_ciphertext_record_len]u8 = undefined;
        var out_buf: [4096]u8 = undefined;
        var reader = conn.reader(self.io, &in_buf);
        var writer = conn.writer(self.io, &out_buf);
        const in = &reader.interface;
        const out = &writer.interface;

        var session = try Session.handshake(self.io, in, out, self.pauses);
        _ = self.handshakes.fetchAdd(1, .monotonic);

        var request: [4096]u8 = undefined;
        var len: usize = 0;
        while (true) {
            len += try session.receive(in, request[len..]);
            if (!std.mem.endsWith(u8, request[0..len], "\r\n\r\n")) continue;
            len = 0;
            try session.server.send(out, .application_data, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok");
            try out.flush();
        }
    }
};

/// One direction's record protection.
const Keys = struct {
    key: [Aead.key_length]u8,
    iv: [Aead.nonce_length]u8,
    seq: u64 = 0,

    fn init(secret: [Hash.digest_length]u8) Keys {
        return .{
            .key = tls.hkdfExpandLabel(Hkdf, secret, "key", "", Aead.key_length),
            .iv = tls.hkdfExpandLabel(Hkdf, secret, "iv", "", Aead.nonce_length),
        };
    }

    fn nextNonce(self: *Keys) [Aead.nonce_length]u8 {
        var nonce = self.iv;
        for (nonce[nonce.len - 8 ..], tls.int(u64, self.seq)) |*n, s| n.* ^= s;
        self.seq += 1;
        return nonce;
    }

    fn send(self: *Keys, out: *std.Io.Writer, content_type: tls.ContentType, bytes: []const u8) !void {
        var clear: [2048]u8 = undefined;
        var cipher: [2048]u8 = undefined;
        var tag: [Aead.tag_length]u8 = undefined;
        @memcpy(clear[0..bytes.len], bytes);
        clear[bytes.len] = @backingInt(content_type);
        const len = bytes.len + 1;
        const header = recordHeader(.application_data, len + tag.len);
        Aead.encrypt(cipher[0..len], &tag, clear[0..len], &header, self.nextNonce(), self.key);
        try out.writeAll(&header);
        try out.writeAll(cipher[0..len]);
        try out.writeAll(&tag);
    }
};

const Session = struct {
    client: Keys,
    server: Keys,

    fn handshake(io: std.Io, in: *std.Io.Reader, out: *std.Io.Writer, pauses: ?*Server.Pauses) !Session {
        var transcript = Hash.init(.{});

        const hello = try in.take(tls.record_header_len);
        const client_hello = try in.take(std.mem.readInt(u16, hello[3..5], .big));
        transcript.update(client_hello);
        const offer = try ClientHello.parse(client_hello);
        if (pauses) |p| {
            p.hello.set(io);
            try p.answer.wait(io);
        }

        const share: X25519.KeyPair = .generate(io);
        const shared = try X25519.scalarmult(share.secret_key, offer.x25519);
        var random: [32]u8 = undefined;
        io.random(&random);
        const extensions = tls.extension(.supported_versions, tls.int(u16, @backingInt(tls.ProtocolVersion.tls_1_3))) ++
            tls.extension(.key_share, tls.int(u16, @backingInt(tls.NamedGroup.x25519)) ++
                tls.int(u16, X25519.public_length) ++ share.public_key);
        const server_hello = message(.server_hello, tls.int(u16, @backingInt(tls.ProtocolVersion.tls_1_2)) ++
            random ++ [1]u8{offer.session_id.len} ++ offer.session_id ++
            tls.int(u16, @backingInt(tls.CipherSuite.AES_128_GCM_SHA256)) ++ [1]u8{0} ++
            tls.int(u16, extensions.len) ++ extensions);
        transcript.update(&server_hello);
        try out.writeAll(&recordHeader(.handshake, server_hello.len));
        try out.writeAll(&server_hello);
        // std's client starts decrypting when it sees this.
        try out.writeAll(&recordHeader(.change_cipher_spec, 1));
        try out.writeByte(1);

        const zeroes: [Hash.digest_length]u8 = @splat(0);
        const empty = tls.emptyHash(Hash);
        const early = Hkdf.extract(&[1]u8{0}, &zeroes);
        const handshake_secret = Hkdf.extract(&tls.hkdfExpandLabel(Hkdf, early, "derived", &empty, Hash.digest_length), &shared);
        const master = Hkdf.extract(&tls.hkdfExpandLabel(Hkdf, handshake_secret, "derived", &empty, Hash.digest_length), &zeroes);
        const server_secret = tls.hkdfExpandLabel(Hkdf, handshake_secret, "s hs traffic", &transcript.peek(), Hash.digest_length);
        var keys: Keys = .init(server_secret);

        const encrypted_extensions = message(.encrypted_extensions, [2]u8{ 0, 0 });
        transcript.update(&encrypted_extensions);
        try keys.send(out, .handshake, &encrypted_extensions);

        var der_buf: [1024]u8 = undefined;
        const der = try certificateDer(&der_buf);
        var buf: [1024 + 32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.writeByte(@backingInt(tls.HandshakeType.certificate));
        try w.writeInt(u24, @intCast(1 + 3 + 3 + der.len + 2), .big);
        try w.writeByte(0); // no request context
        try w.writeInt(u24, @intCast(3 + der.len + 2), .big);
        try w.writeInt(u24, @intCast(der.len), .big);
        try w.writeAll(der);
        try w.writeInt(u16, 0, .big); // no extensions
        transcript.update(w.buffered());
        try keys.send(out, .handshake, w.buffered());

        var secret_key: [Ecdsa.SecretKey.encoded_length]u8 = undefined;
        _ = try std.fmt.hexToBytes(&secret_key, certificate_key);
        const signing: Ecdsa.KeyPair = try .fromSecretKey(try .fromBytes(secret_key));
        const context: [64]u8 = @splat(' ');
        const signature = try signing.sign(&(context ++ "TLS 1.3, server CertificateVerify\x00".* ++ transcript.peek()), null);
        var signature_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
        const signature_der = signature.toDer(&signature_buf);
        w = .fixed(&buf);
        try w.writeByte(@backingInt(tls.HandshakeType.certificate_verify));
        try w.writeInt(u24, @intCast(2 + 2 + signature_der.len), .big);
        try w.writeInt(u16, @backingInt(tls.SignatureScheme.ecdsa_secp256r1_sha256), .big);
        try w.writeInt(u16, @intCast(signature_der.len), .big);
        try w.writeAll(signature_der);
        transcript.update(w.buffered());
        try keys.send(out, .handshake, w.buffered());

        const finished_key = tls.hkdfExpandLabel(Hkdf, server_secret, "finished", "", Hmac.key_length);
        const finished = message(.finished, tls.hmac(Hmac, &transcript.peek(), finished_key));
        transcript.update(&finished);
        try keys.send(out, .handshake, &finished);
        try out.flush();
        if (pauses) |p| try p.read.wait(io);

        // The client's change_cipher_spec, then its Finished: it accepted
        // the certificate. A client that didn't closed the connection.
        for (0..2) |_| {
            const header = try in.take(tls.record_header_len);
            if (header[0] == @backingInt(tls.ContentType.alert)) return error.TlsAlert;
            _ = try in.take(std.mem.readInt(u16, header[3..5], .big));
        }

        const hash = transcript.peek();
        return .{
            .client = .init(tls.hkdfExpandLabel(Hkdf, master, "c ap traffic", &hash, Hash.digest_length)),
            .server = .init(tls.hkdfExpandLabel(Hkdf, master, "s ap traffic", &hash, Hash.digest_length)),
        };
    }

    /// One record's application data, which may be empty.
    fn receive(self: *Session, in: *std.Io.Reader, dest: []u8) !usize {
        const header = (try in.takeArray(tls.record_header_len)).*;
        const record = try in.take(std.mem.readInt(u16, header[3..5], .big));
        if (record.len < 1 + Aead.tag_length) return error.TlsDecodeError;
        var clear: [4096]u8 = undefined;
        const len = record.len - Aead.tag_length;
        if (len > clear.len or len - 1 > dest.len) return error.TlsRecordOverflow;
        try Aead.decrypt(clear[0..len], record[0..len], record[len..][0..Aead.tag_length].*, &header, self.client.nextNonce(), self.client.key);
        if (clear[len - 1] != @backingInt(tls.ContentType.application_data)) return error.TlsUnexpectedMessage;
        @memcpy(dest[0 .. len - 1], clear[0 .. len - 1]);
        return len - 1;
    }
};

/// What the handshake needs of the client's offer.
const ClientHello = struct {
    session_id: [32]u8,
    x25519: [X25519.public_length]u8,

    fn parse(bytes: []const u8) !ClientHello {
        var r: std.Io.Reader = .fixed(bytes);
        _ = try r.take(1 + 3 + 2 + 32); // type, length, version, random
        if (try r.takeByte() != 32) return error.TlsDecodeError;
        const session_id = (try r.takeArray(32)).*;
        _ = try r.take(try r.takeInt(u16, .big)); // cipher suites
        _ = try r.take(try r.takeByte()); // compression methods
        _ = try r.takeInt(u16, .big);
        while (true) {
            const kind = try r.takeInt(u16, .big);
            const extension = try r.take(try r.takeInt(u16, .big));
            if (kind != @backingInt(tls.ExtensionType.key_share)) continue;
            var shares: std.Io.Reader = .fixed(extension[2..]);
            while (true) {
                const group = try shares.takeInt(u16, .big);
                const key = try shares.take(try shares.takeInt(u16, .big));
                if (group != @backingInt(tls.NamedGroup.x25519)) continue;
                if (key.len != X25519.public_length) return error.TlsDecodeError;
                return .{ .session_id = session_id, .x25519 = key[0..X25519.public_length].* };
            }
        }
    }
};

fn recordHeader(content_type: tls.ContentType, len: usize) [tls.record_header_len]u8 {
    return [1]u8{@backingInt(content_type)} ++ tls.int(u16, @backingInt(tls.ProtocolVersion.tls_1_2)) ++ tls.int(u16, @intCast(len));
}

fn message(comptime kind: tls.HandshakeType, body: anytype) [1 + 3 + body.len]u8 {
    return [1]u8{@backingInt(kind)} ++ tls.int(u24, body.len) ++ body;
}

fn certificateDer(buf: []u8) ![]const u8 {
    const begin = "-----BEGIN CERTIFICATE-----";
    const end = std.mem.find(u8, certificate_pem, "-----END").?;
    return buf[0..try std.base64.standard.decoderWithIgnore("\n").decode(buf, certificate_pem[begin.len..end])];
}
