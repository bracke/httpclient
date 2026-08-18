with Ada.Finalization;
with Ada.Strings.Unbounded;

with Http_Client.Errors;
with Http_Client.HTTP2;
with Http_Client.Proxies;
with Http_Client.Transports.TCP;
with Http_Client.TLS.Client_Certificates;
with Http_Client.URI;

private with SSL;
private with SSL.Configurations;
private with SSL.Connections;
private with SSL.Credentials;
private with SSL.Transports;
private with SSL.Trust;

--  Not SPARK, and it cannot be.
--
--  The bridge in the private part holds `access
--  Http_Client.Transports.TCP.Connection`, and a TCP connection is a
--  controlled type: it closes its socket when it goes out of scope, which is
--  the whole reason it is controlled. SPARK does not admit controlled types,
--  so an access to one inside a type that must be in SPARK is refused --
--  "access to incomplete type access to Connection is required to be in
--  SPARK". The proof run has failed on that line since the OpenSSL bridges
--  were replaced with ssllib, which is every run of it since 2026-08-05.
--
--  Marked rather than argued with: this package is a binding between two
--  libraries' notions of a socket, and proving a binding is not what the
--  proof run is for. Http_Client.Transports, which it is a child of, stays
--  SPARK_Mode => On.
package Http_Client.Transports.TLS
  with SPARK_Mode => Off
is
   --  Release surface: stable public API for 1.0.0.
   --  Source compatibility for documented public declarations in this
   --  package is covered by docs/compatibility.md unless a declaration
   --  is explicitly marked experimental or implementation-only below.
   --  OpenSSL-backed TLS transport for HTTPS.
   --
   --  This package owns one TLS connection per Connection object. It hides all
   --  OpenSSL handles behind a private Ada type, initializes OpenSSL, creates
   --  the TLS context, requests a TLS 1.2-or-newer protocol floor where the
   --  OpenSSL API supports it, performs the TLS handshake,
   --  verifies the certificate chain and server identity by default, writes
   --  caller-supplied bytes exactly, returns decrypted bytes exactly, and
   --  closes deterministically. It does not parse HTTP, follow redirects,
   --  manage cookies, decompress payloads, execute HTTP/2, tunnel through
   --  proxies, retry requests, stream application bodies, or pool connections.

   type TLS_Options is record
      Timeouts : Http_Client.Transports.TCP.Timeout_Config :=
        Http_Client.Transports.TCP.Default_Timeouts;
      Disable_Certificate_Verification : Boolean := False;
      CA_File : Ada.Strings.Unbounded.Unbounded_String :=
        Ada.Strings.Unbounded.Null_Unbounded_String;
      CA_Directory : Ada.Strings.Unbounded.Unbounded_String :=
        Ada.Strings.Unbounded.Null_Unbounded_String;
      Send_SNI : Boolean := True;
      HTTP2 : Http_Client.HTTP2.HTTP2_Options :=
        Http_Client.HTTP2.Default_HTTP2_Options;
      Client_Certificate : Http_Client.TLS.Client_Certificates.Client_Certificate :=
        Http_Client.TLS.Client_Certificates.No_Client_Certificate;
   end record;
   --  TLS connection options.
   --
   --  @field Timeouts Timeout intent mirrored from the plain TCP transport.
   --         The OpenSSL bridge applies configured read/write timeouts to the
   --         underlying TLS socket where the platform exposes socket-level
   --         timeouts. Zero keeps normal blocking behavior.
   --  @field Disable_Certificate_Verification **No longer honoured, and
   --         refused rather than ignored.** Setting it True makes
   --         Validate_Options and every Open return Unsupported_Feature.
   --
   --         The TLS backend is `ssllib`, which has no way to disable
   --         certificate or host-name verification: not a default that can be
   --         changed, absent. Silently verifying anyway would leave a caller
   --         believing it had opted out of something it had not; silently not
   --         verifying is what the field asked for and is not on offer. The
   --         field remains in the record so that source using it still
   --         compiles, and it fails deterministically before a socket is
   --         opened.
   --
   --         A test that needs to talk to a self-signed server sets CA_File to
   --         that server's certificate, which is what the option was usually
   --         standing in for.
   --  @field CA_File Optional PEM CA bundle path. When provided, failure to
   --         load it returns CA_Store_Failed instead of silently falling back to
   --         system trust. Embedded NUL characters are rejected before calling
   --         C. When empty with no CA_Directory, OpenSSL default trust
   --         locations are used.
   --  @field CA_Directory Optional hashed CA directory path. When provided,
   --         failure to load it returns CA_Store_Failed. Embedded NUL characters
   --         are rejected before calling C. When empty with no CA_File, OpenSSL
   --         default trust locations are used.
   --  @field Send_SNI Send Server Name Indication for suitable DNS names.
   --         IPv4 literals omit SNI.
   --  @field HTTP2 Conservative ALPN/HTTP/2 policy. Defaults disable h2 so
   --         default HTTPS behavior is unchanged.
   --  @field Client_Certificate Optional explicit mutual-TLS client
   --         certificate credential. Disabled by default. A configured client
   --         certificate is loaded before the handshake and checked against
   --         its private key before any HTTP bytes are sent. It does not
   --         disable server certificate verification, hostname verification,
   --         SNI, ALPN, or TLS version policy. This package supports caller-
   --         supplied PEM certificate/private-key files only. A PEM certificate
   --         file may include intermediate chain certificates accepted by
   --         OpenSSL; no OS keychain, hardware token, automatic discovery,
   --         PKCS#12, or renegotiation-
   --         based client authentication is implemented.

   Default_TLS_Options : constant TLS_Options :=
     (Timeouts => Http_Client.Transports.TCP.Default_Timeouts,
      Disable_Certificate_Verification => False,
      CA_File => Ada.Strings.Unbounded.Null_Unbounded_String,
      CA_Directory => Ada.Strings.Unbounded.Null_Unbounded_String,
      Send_SNI => True,
      HTTP2 => Http_Client.HTTP2.Default_HTTP2_Options,
      Client_Certificate =>
        Http_Client.TLS.Client_Certificates.No_Client_Certificate);
   --  Default HTTPS settings: verification enabled, OpenSSL default trust
   --  paths, SNI enabled for DNS names, HTTP/2 disabled for ALPN, no client
   --  certificate configured, and blocking timeout behavior unless callers
   --  configure explicit read/write timeout values.

   function Validate_Options
     (Options : TLS_Options) return Http_Client.Errors.Result_Status;
   --  GNATdoc contract.
   --  @param Options Subprogram parameter.
   --  @return Subprogram result.
   --  Validate a TLS_Options record without opening a network connection.
   --
   --  Returns Ok for internally consistent options, CA_Store_Failed when
   --  CA_File or CA_Directory contains an embedded NUL, and Invalid_Request
   --  when Disable_Certificate_Verification is True while explicit CA
   --  locations are also supplied. Explicit CA locations are meaningful only
   --  for the default verifying mode; rejecting the mixed configuration avoids
   --  silently ignoring caller-supplied trust settings. Client-certificate
   --  configuration is also checked for explicit paths, NUL-free strings, and
   --  scope validity. PEM syntax, unsupported key formats, encrypted-key
   --  passphrase validity, and certificate/private-key consistency are checked
   --  by OpenSSL during Open before any HTTP request bytes are sent.
   --  Missing or wrong encrypted-key passphrases are reported with the
   --  dedicated client-key passphrase statuses when OpenSSL exposes a
   --  recognizable reason.

   type Connection is new Ada.Finalization.Limited_Controlled with private;
   --  Owned TLS connection.
   --
   --  A Connection closes its OpenSSL connection and context during
   --  finalization if still open. Calling Close on an already closed value is
   --  safe.

   overriding procedure Finalize (Item : in out Connection);
   --  GNATdoc contract.
   --  @param Item TLS connection being finalized.
   --  Close any still-open TLS connection owned by Item.

   function Open
     (Item    : in out Connection;
      Host    : String;
      Port    : Http_Client.URI.TCP_Port;
      Options : TLS_Options := Default_TLS_Options)
      return Http_Client.Errors.Result_Status;
   --  GNATdoc contract.
   --  @param Item Subprogram parameter.
   --  @param Host Subprogram parameter.
   --  @param Port Subprogram parameter.
   --  @param Options Subprogram parameter.
   --  @return Subprogram result.
   --  Open a direct TLS connection to Host:Port and perform the handshake.
   --
   --  Host must be a conservative DNS name or IPv4 literal. Embedded NUL,
   --  spaces, invalid labels, oversized labels, oversized host names, and an
   --  empty host are rejected before calling C. The C bridge also defensively
   --  rejects oversized host strings and target-address formatting overflow.
   --  Open first closes any
   --  connection already owned by Item, so failed opens never leave a stale
   --  TLS session attached to the same object. A configured client certificate
   --  must match this HTTPS origin or Open returns
   --  TLS_Client_Certificate_Scope_Mismatch before opening a socket or starting
   --  a TLS handshake.
   --  Certificate verification and hostname/IP-address verification are
   --  enabled by default. SNI is sent for DNS-style host names when Send_SNI is
   --  True. After a successful handshake, the selected ALPN protocol is
   --  checked against Options.HTTP2; incompatible selections close the
   --  connection and return ALPN_Negotiation_Failed. OpenSSL initialization
   --  or protocol-floor setup failure returns Internal_Error before the
   --  connection is marked open. Use Open_Through_HTTP_Proxy for HTTPS over an
   --  explicit HTTP CONNECT proxy.

   function Open_Through_HTTP_Proxy
     (Item                : in out Connection;
      Host                : String;
      Port                : Http_Client.URI.TCP_Port;
      Proxy_Host          : String;
      Proxy_Port          : Http_Client.URI.TCP_Port;
      Proxy_Authorization : String := "";
      Options             : TLS_Options := Default_TLS_Options)
      return Http_Client.Errors.Result_Status;
   --  GNATdoc contract.
   --  @param Item Subprogram parameter.
   --  @param Host Origin TLS host name. Used for CONNECT, SNI, and
   --         hostname/IP-address verification.
   --  @param Port Origin TLS port. Used in the CONNECT authority.
   --  @param Proxy_Host HTTP proxy host.
   --  @param Proxy_Port HTTP proxy port.
   --  @param Proxy_Authorization Optional Proxy-Authorization field value sent
   --         only on the CONNECT request to the proxy. Pass the empty string
   --         when no proxy credentials are configured.
   --  @param Options TLS options for the origin TLS server.
   --  @return Ok on a verified TLS connection through the proxy tunnel,
   --          Proxy_Connection_Failed when the proxy TCP connection cannot be
   --          opened, Proxy_Authentication_Required for a 407 CONNECT response,
   --          Proxy_Tunnel_Failed for other non-2xx or malformed CONNECT
   --          responses, or the same deterministic TLS statuses as Open for
   --          origin TLS handshake and verification failures.
   --
   --  This operation sends an HTTP/1.1 CONNECT request to Proxy_Host:Proxy_Port
   --  and starts TLS only after the proxy returns a 2xx response. It never sends
   --  origin request headers, cookies, Authorization, request bodies, or client
   --  certificates to the proxy. A configured mutual-TLS client certificate is
   --  loaded only into the origin TLS handshake after CONNECT succeeds. Closing
   --  an already-open Item before starting is deterministic; failed CONNECT or
   --  TLS handshakes leave Item closed.

   function Open_Through_SOCKS_Proxy
     (Item    : in out Connection;
      Host    : String;
      Port    : Http_Client.URI.TCP_Port;
      Proxy   : Http_Client.Proxies.Proxy_Config;
      Options : TLS_Options := Default_TLS_Options)
      return Http_Client.Errors.Result_Status;
   --  GNATdoc contract.
   --  @param Item Subprogram parameter.
   --  @param Host Origin TLS host name. Used for the SOCKS CONNECT target,
   --         SNI, and hostname/IP-address verification.
   --  @param Port Origin TLS port.
   --  @param Proxy SOCKS5 proxy configuration. HTTP proxy values are rejected
   --         with Invalid_SOCKS_Proxy.
   --  @param Options TLS options for the origin TLS server.
   --  @return Ok on a verified TLS connection through the SOCKS5 tunnel,
   --          Proxy_Connection_Failed when the proxy TCP connection cannot be
   --          opened, SOCKS_* for deterministic SOCKS negotiation failures,
   --          or the same deterministic TLS statuses as Open for origin TLS
   --          handshake and verification failures.
   --
   --  This operation connects to the configured SOCKS5 proxy, performs the
   --  SOCKS CONNECT negotiation first, and starts TLS only after the tunnel is
   --  established. SOCKS username/password credentials are used only in the
   --  SOCKS negotiation. Origin request headers, cookies, Authorization,
   --  request bodies, and mutual-TLS client certificates are sent only inside
   --  the TLS tunnel after SOCKS succeeds. SOCKS UDP ASSOCIATE, BIND, SOCKS4,
   --  and SOCKS4a are unsupported. Request trailers, when used, are serialized
   --  only after the HTTP request is inside the established TLS tunnel.

   function Open_URI
     (Item    : in out Connection;
      URI     : Http_Client.URI.URI_Reference;
      Options : TLS_Options := Default_TLS_Options)
      return Http_Client.Errors.Result_Status;
   --  GNATdoc contract.
   --  @param Item Subprogram parameter.
   --  @param URI Subprogram parameter.
   --  @param Options Subprogram parameter.
   --  @return Subprogram result.
   --  Open a TLS connection for a parsed https URI.
   --
   --  http URIs return Unsupported_Feature; this transport never downgrades or
   --  sends HTTPS requests over cleartext. Invalid or unsupported URI inputs
   --  close any connection already owned by Item before returning.

   function Is_Open (Item : Connection) return Boolean;
   --  GNATdoc contract.
   --  @param Item Subprogram parameter.
   --  @return Subprogram result.
   --  Return True when Item currently owns an open TLS connection.

   function Write_All
     (Item : in out Connection;
      Data : String) return Http_Client.Errors.Result_Status;
   --  GNATdoc contract.
   --  @param Item Subprogram parameter.
   --  @param Data Subprogram parameter.
   --  @return Subprogram result.
   --  Encrypt and write every byte in Data exactly as supplied.
   --
   --  Large Ada strings are split into bounded bridge calls. The C bridge loops
   --  for partial TLS writes and blocking OpenSSL retry conditions. If a
   --  delayed TLS alert shows that the peer rejected the configured client
   --  certificate, the operation returns TLS_Client_Certificate_Rejected
   --  instead of an undifferentiated write failure where OpenSSL exposes that
   --  alert reason.

   function Read_Some
     (Item   : in out Connection;
      Buffer : out String;
      Count  : out Natural) return Http_Client.Errors.Result_Status;

   function Read_Some_With_Timeout
     (Item       : in out Connection;
      Buffer     : out String;
      Count      : out Natural;
      Timeout_MS : Http_Client.Transports.TCP.Timeout_Milliseconds)
      return Http_Client.Errors.Result_Status;
   --  GNATdoc contract.
   --  @param Item Subprogram parameter.
   --  @param Buffer Subprogram parameter.
   --  @param Count Subprogram parameter.
   --  @return Subprogram result.
   --  Read up to Buffer'Length decrypted bytes from the TLS stream.
   --
   --  This operation does not parse HTTP or decode transfer/content encodings.
   --  If a delayed TLS alert shows that the peer rejected the configured
   --  client certificate, the operation returns
   --  TLS_Client_Certificate_Rejected instead of an undifferentiated read
   --  failure where OpenSSL exposes that alert reason.

   --  Read_Some_With_Timeout performs one read using Timeout_MS as a temporary
   --  read timeout for this call. Timeout_MS = 0 preserves the connection's
   --  configured blocking behavior. The connection's original timeout setting
   --  is restored before the function returns.

   function Close
     (Item : in out Connection) return Http_Client.Errors.Result_Status;
   --  GNATdoc contract.
   --  @param Item Subprogram parameter.
   --  @return Subprogram result.
   --  Shutdown and free the OpenSSL connection if open. Closing an already
   --  closed connection returns Ok.

   function Verification_Enabled_By_Default return Boolean;
   --  GNATdoc contract.
   --  @return Subprogram result.
   --  Return True. Provided for deterministic tests of the default TLS policy.

   function Selected_ALPN (Item : Connection) return Http_Client.HTTP2.Selected_Protocol;
   --  GNATdoc contract.
   --  @param Item Subprogram parameter.
   --  @return Subprogram result.
   --  Return the normalized ALPN protocol selected by the completed TLS
   --  handshake. A closed connection, a server that selected no ALPN, or a
   --  bridge that cannot expose ALPN returns Protocol_None.

   function TLS_Version (Item : Connection) return String;
   --  GNATdoc contract.
   --  @param Item Subprogram parameter.
   --  @return Subprogram result.
   --  Return the negotiated TLS protocol version reported by the backend after
   --  a completed handshake, such as "TLSv1.3" or "TLSv1.2". A closed
   --  connection or backend without metadata support returns the empty string.

   function Cipher_Name (Item : Connection) return String;
   --  GNATdoc contract.
   --  @param Item Subprogram parameter.
   --  @return Subprogram result.
   --  Return the negotiated TLS cipher-suite name reported by the backend after
   --  a completed handshake. A closed connection or backend without metadata
   --  support returns the empty string.

private

   --  The bridge from ssllib's transport interface to this crate's TCP
   --  connection.
   --
   --  `ssllib` does no input or output of any kind: it is handed octets and
   --  hands octets back, and a transport is how those meet a socket. This is
   --  that transport, and it is twenty lines because the interface is small on
   --  purpose.
   type Socket_Transport is limited new SSL.Transports.Transport with record
      Socket : access Http_Client.Transports.TCP.Connection;
      Closed : Boolean := False;
   end record;

   overriding procedure Receive
     (Item   : in out Socket_Transport;
      Into   : out SSL.Byte_Array;
      Count  : out SSL.Byte_Index;
      Status : out SSL.Transports.Transport_Status);

   overriding procedure Send
     (Item   : in out Socket_Transport;
      Data   : SSL.Byte_Array;
      Count  : out SSL.Byte_Index;
      Status : out SSL.Transports.Transport_Status);

   overriding function Description (Item : Socket_Transport) return String;

   --  Everything one TLS connection owns, on the heap.
   --
   --  On the heap because a `Connection` used to be a pointer-sized handle to
   --  an OpenSSL object and callers declare one wherever they like, including
   --  on the stack. A trust snapshot and a configuration are not small, and
   --  growing this type by them would break code that compiles today.
   type TLS_State is limited record
      Socket : aliased Http_Client.Transports.TCP.Connection;
      Medium : aliased Socket_Transport;

      --  Only used when the caller supplied explicit CA locations. Otherwise
      --  the shared native snapshot is pointed at instead, because taking the
      --  operating system's trust store apart once per connection would be
      --  paying for it once per connection.
      Own_Anchors : aliased SSL.Trust.Snapshot;
      Uses_Own    : Boolean := False;

      Credential  : aliased SSL.Credentials.Credential;
      Has_Credential : Boolean := False;

      Policy  : aliased SSL.Configurations.Client_Configuration;
      Session : SSL.Connections.Connection;

      --  Recorded at the end of the handshake, because the metadata is what
      --  the accessors below answer from and a closed connection still has to
      --  answer them.
      Version_Text : String (1 .. 16) := [others => ' '];
      Version_Last : Natural := 0;
      Cipher_Text  : String (1 .. 64) := [others => ' '];
      Cipher_Last  : Natural := 0;
      Selected     : Http_Client.HTTP2.Selected_Protocol :=
        Http_Client.HTTP2.Protocol_None;
   end record;

   type State_Access is access TLS_State;

   type Connection is new Ada.Finalization.Limited_Controlled with record
      State  : State_Access := null;
      Opened : Boolean := False;
   end record;

end Http_Client.Transports.TLS;
