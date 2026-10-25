with Ada.Directories;
with Ada.Text_IO;
with Ada.Unchecked_Deallocation;

with SSL.ALPN;
with SSL.Cipher_Suites;
with SSL.Blocking;
with SSL.Clients;
with SSL.Clocks;
with SSL.Connection_Metadata;
with SSL.Errors;
with SSL.Limits;
with SSL.Server_Names;
with SSL.Versions;

with Http_Client.Proxies; use Http_Client.Proxies;
with Http_Client.Transports.SOCKS;

package body Http_Client.Transports.TLS
  with SPARK_Mode => Off
is
   use type Http_Client.Errors.Result_Status;
   use type Ada.Strings.Unbounded.Unbounded_String;
   use type Http_Client.HTTP2.HTTP2_Mode;
   use type SSL.Byte_Index;
   use type SSL.Transports.Transport_Status;
   use type Http_Client.URI.Host_Kind;
   use type Http_Client.Transports.TCP.Timeout_Milliseconds;
   use type SSL.Errors.Error_Category;
   use type SSL.Versions.Protocol_Version;

   --  How much plaintext one bridge call moved. Kept as the bound on one
   --  ssllib write, so that a caller handing over a megabyte still meets a
   --  bounded loop rather than a bounded refusal.
   Max_Bridge_IO : constant Natural := 32_768;

   --  How long a handshake may take. The transport's own read and write
   --  timeouts bound each socket operation; this bounds the whole exchange, so
   --  that a peer feeding one octet per timeout period cannot hold a
   --  connection open indefinitely.
   Handshake_Timeout_MS : constant := 30_000;

   procedure Free is new Ada.Unchecked_Deallocation (TLS_State, State_Access);

   ---------------------------------------------------------------------------
   --  The transport ssllib is handed
   ---------------------------------------------------------------------------

   overriding procedure Receive
     (Item   : in out Socket_Transport;
      Into   : out SSL.Byte_Array;
      Count  : out SSL.Byte_Index;
      Status : out SSL.Transports.Transport_Status)
   is
      Buffer : String (1 .. Natural (Into'Length));
      Taken  : Natural;
      Result : Http_Client.Errors.Result_Status;
   begin
      Into := [others => 0];
      Count := 0;

      if Item.Closed or else Item.Socket = null then
         Status := SSL.Transports.End_Of_Stream;
         return;
      end if;

      Result := Http_Client.Transports.TCP.Read_Some
        (Item.Socket.all, Buffer, Taken);

      if Result = Http_Client.Errors.End_Of_Stream then
         Item.Closed := True;
         Status := SSL.Transports.End_Of_Stream;
         return;
      end if;

      if Result /= Http_Client.Errors.Ok then
         Status := SSL.Transports.Failed;
         return;
      end if;

      for Offset in 0 .. Taken - 1 loop
         Into (SSL.Byte_Index (Natural (Into'First) + Offset)) :=
           SSL.Byte (Character'Pos (Buffer (Buffer'First + Offset)));
      end loop;
      Count := SSL.Byte_Index (Taken);
      Status := SSL.Transports.Ok;
   end Receive;

   overriding procedure Send
     (Item   : in out Socket_Transport;
      Data   : SSL.Byte_Array;
      Count  : out SSL.Byte_Index;
      Status : out SSL.Transports.Transport_Status)
   is
      Buffer : String (1 .. Natural (Data'Length));
      Result : Http_Client.Errors.Result_Status;
   begin
      Count := 0;

      if Item.Closed or else Item.Socket = null then
         Status := SSL.Transports.End_Of_Stream;
         return;
      end if;

      for Offset in 0 .. Buffer'Length - 1 loop
         Buffer (Buffer'First + Offset) :=
           Character'Val (Natural (Data (SSL.Byte_Index (Natural (Data'First) + Offset))));
      end loop;

      --  Write_All either places every octet or fails. ssllib is told the
      --  whole span went, which is true, and a partial write is a failure
      --  rather than a number to loop on -- the socket layer has already done
      --  that looping.
      Result := Http_Client.Transports.TCP.Write_All (Item.Socket.all, Buffer);
      if Result /= Http_Client.Errors.Ok then
         Status := SSL.Transports.Failed;
         return;
      end if;

      Count := Data'Length;
      Status := SSL.Transports.Ok;
   end Send;

   overriding function Description (Item : Socket_Transport) return String is
     ("httpclient tcp socket" & (if Item.Closed then " (closed)" else ""));

   function Contains_NUL (Text : String) return Boolean is
   begin
      for Ch of Text loop
         if Ch = Character'Val (0) then
            return True;
         end if;
      end loop;

      return False;
   end Contains_NUL;

   function Unbounded_Contains_NUL
     (Value : Ada.Strings.Unbounded.Unbounded_String) return Boolean
   is
   begin
      return Contains_NUL (Ada.Strings.Unbounded.To_String (Value));
   end Unbounded_Contains_NUL;

   function Unbounded_Is_Nonempty
     (Value : Ada.Strings.Unbounded.Unbounded_String) return Boolean
   is
   begin
      return Ada.Strings.Unbounded.Length (Value) > 0;
   end Unbounded_Is_Nonempty;

   function Validate_Options
     (Options : TLS_Options) return Http_Client.Errors.Result_Status
   is
      Has_Explicit_CA : constant Boolean :=
        Unbounded_Is_Nonempty (Options.CA_File)
        or else Unbounded_Is_Nonempty (Options.CA_Directory);
   begin
      if Unbounded_Contains_NUL (Options.CA_File)
        or else Unbounded_Contains_NUL (Options.CA_Directory)
      then
         return Http_Client.Errors.CA_Store_Failed;
      end if;

      --  Verification cannot be turned off, and saying so here is what makes
      --  that deterministic: a caller learns it from Validate_Options, without
      --  opening a socket.
      --
      --  `ssllib` has no switch for it -- not disabled by default, absent. The
      --  old OpenSSL bridge honoured this option by calling SSL_set_verify with
      --  SSL_VERIFY_NONE, and there is nothing to call now. Silently verifying
      --  anyway would leave a caller believing it had opted out; silently not
      --  verifying is what the option asked for and is not on offer. Refusing
      --  is the only answer that is true.
      if Options.Disable_Certificate_Verification then
         return Http_Client.Errors.Unsupported_Feature;
      end if;

      if Options.Disable_Certificate_Verification and then Has_Explicit_CA then
         return Http_Client.Errors.Invalid_Request;
      end if;

      declare
         Credential_Status : constant Http_Client.Errors.Result_Status :=
           Http_Client.TLS.Client_Certificates.Validate
             (Options.Client_Certificate);
      begin
         if Credential_Status /= Http_Client.Errors.Ok then
            return Credential_Status;
         end if;
      end;

      return Http_Client.HTTP2.Validate (Options.HTTP2);
   end Validate_Options;

   function Host_Syntax_Is_Valid (Host : String) return Boolean is
      Label_Start         : Positive := Host'First;
      Dot_Count           : Natural := 0;
      All_IPv4_Characters : Boolean := True;

      function Is_Hex_Digit (Ch : Character) return Boolean is
      begin
         return
           (Ch in '0' .. '9') or else
           (Ch in 'a' .. 'f') or else
           (Ch in 'A' .. 'F');
      end Is_Hex_Digit;

      function Contains_Colon (Text : String) return Boolean is
      begin
         for Ch of Text loop
            if Ch = ':' then
               return True;
            end if;
         end loop;

         return False;
      end Contains_Colon;

      function Is_Allowed_Host_Character (Ch : Character) return Boolean is
      begin
         return
           (Ch in 'a' .. 'z') or else
           (Ch in 'A' .. 'Z') or else
           (Ch in '0' .. '9') or else
           Ch = '-' or else
           Ch = '.';
      end Is_Allowed_Host_Character;

      function Label_Is_Well_Formed
        (First_Index : Positive;
         Last_Index  : Natural) return Boolean
      is
      begin
         if Last_Index < First_Index then
            return False;
         end if;

         if Last_Index - First_Index + 1 > 63 then
            return False;
         end if;

         return
           Host (First_Index) /= '-' and then
           Host (Last_Index) /= '-';
      end Label_Is_Well_Formed;

      function IPv4_Literal_Is_Valid return Boolean is
         Octet_Start : Positive := Host'First;
         Octets      : Natural := 0;

         function Octet_Is_Valid
           (First_Index : Positive;
            Last_Index  : Natural) return Boolean
         is
            Value : Natural := 0;
         begin
            if Last_Index < First_Index then
               return False;
            end if;

            for I in First_Index .. Last_Index loop
               if Host (I) not in '0' .. '9' then
                  return False;
               end if;

               Value :=
                 Value * 10 +
                 Character'Pos (Host (I)) - Character'Pos ('0');

               if Value > 255 then
                  return False;
               end if;
            end loop;

            return True;
         end Octet_Is_Valid;
      begin
         for I in Host'Range loop
            if Host (I) = '.' then
               Octets := Octets + 1;

               if not Octet_Is_Valid (Octet_Start, I - 1) then
                  return False;
               end if;

               if I = Host'Last then
                  return False;
               end if;

               Octet_Start := I + 1;
            end if;
         end loop;

         Octets := Octets + 1;

         return
           Octets = 4 and then
           Octet_Is_Valid (Octet_Start, Host'Last);
      end IPv4_Literal_Is_Valid;

      function IPv6_Literal_Is_Valid return Boolean is
         Double_Colon : Natural := 0;

         function Contains_Dot (Text : String) return Boolean is
         begin
            for Ch of Text loop
               if Ch = '.' then
                  return True;
               end if;
            end loop;

            return False;
         end Contains_Dot;

         function IPv4_Tail_Is_Valid (Text : String) return Boolean is
            Octet_Start : Positive := Text'First;
            Octets      : Natural := 0;

            function Octet_Is_Valid
              (First_Index : Positive;
               Last_Index  : Natural) return Boolean
            is
               Value : Natural := 0;
            begin
               if Last_Index < First_Index then
                  return False;
               end if;

               for I in First_Index .. Last_Index loop
                  if Text (I) not in '0' .. '9' then
                     return False;
                  end if;

                  Value :=
                    Value * 10 +
                    Character'Pos (Text (I)) - Character'Pos ('0');

                  if Value > 255 then
                     return False;
                  end if;
               end loop;

               return True;
            end Octet_Is_Valid;
         begin
            if Text'Length = 0 then
               return False;
            end if;

            for I in Text'Range loop
               if Text (I) = '.' then
                  Octets := Octets + 1;

                  if not Octet_Is_Valid (Octet_Start, I - 1) then
                     return False;
                  end if;

                  if I = Text'Last then
                     return False;
                  end if;

                  Octet_Start := I + 1;
               end if;
            end loop;

            Octets := Octets + 1;

            return Octets = 4 and then Octet_Is_Valid (Octet_Start, Text'Last);
         end IPv4_Tail_Is_Valid;

         function Hextet_Is_Valid (Text : String) return Boolean is
         begin
            if Text'Length = 0 or else Text'Length > 4 then
               return False;
            end if;

            for Ch of Text loop
               if not Is_Hex_Digit (Ch) then
                  return False;
               end if;
            end loop;

            return True;
         end Hextet_Is_Valid;

         function Count_Part
           (Text            : String;
            Allow_IPv4_Tail : Boolean;
            Count           : out Natural) return Boolean
         is
            Segment_Start : Natural := Text'First;
            Saw_IPv4_Tail : Boolean := False;
         begin
            Count := 0;

            if Text'Length = 0 then
               return True;
            end if;

            for I in Text'Range loop
               if Text (I) = ':' then
                  if I = Segment_Start then
                     return False;
                  end if;

                  declare
                     Segment : constant String := Text (Segment_Start .. I - 1);
                  begin
                     if Contains_Dot (Segment) then
                        return False;
                     end if;

                     if not Hextet_Is_Valid (Segment) then
                        return False;
                     end if;
                  end;

                  Count := Count + 1;
                  Segment_Start := I + 1;
               end if;
            end loop;

            if Segment_Start > Text'Last then
               return False;
            end if;

            declare
               Segment : constant String := Text (Segment_Start .. Text'Last);
            begin
               if Contains_Dot (Segment) then
                  if not Allow_IPv4_Tail or else not IPv4_Tail_Is_Valid (Segment) then
                     return False;
                  end if;
                  Saw_IPv4_Tail := True;
                  Count := Count + 2;
               elsif Hextet_Is_Valid (Segment) then
                  Count := Count + 1;
               else
                  return False;
               end if;
            end;

            return (not Saw_IPv4_Tail) or else Count >= 2;
         end Count_Part;

         Left_Count  : Natural := 0;
         Right_Count : Natural := 0;
      begin
         if Host'Length = 0 then
            return False;
         end if;

         for I in Host'Range loop
            if Host (I) = '%' then
               return False;
            end if;

            if I < Host'Last and then Host (I) = ':' and then Host (I + 1) = ':' then
               if Double_Colon /= 0 then
                  return False;
               end if;
               Double_Colon := I;
            end if;
         end loop;

         if Double_Colon = 0 then
            if not Count_Part (Host, True, Left_Count) then
               return False;
            end if;
            return Left_Count = 8;
         end if;

         if Double_Colon > Host'First then
            if not Count_Part (Host (Host'First .. Double_Colon - 1), False, Left_Count) then
               return False;
            end if;
         end if;

         if Double_Colon + 2 <= Host'Last then
            if not Count_Part (Host (Double_Colon + 2 .. Host'Last), True, Right_Count) then
               return False;
            end if;
         end if;

         return Left_Count + Right_Count < 8;
      end IPv6_Literal_Is_Valid;
   begin
      if Host'Length = 0 or else Host'Length > 253 then
         return False;
      end if;

      if Contains_Colon (Host) then
         return IPv6_Literal_Is_Valid;
      end if;

      for I in Host'Range loop
         declare
            Ch : constant Character := Host (I);
         begin
            if not Is_Allowed_Host_Character (Ch) then
               return False;
            end if;

            if Ch = '.' then
               Dot_Count := Dot_Count + 1;

               if not Label_Is_Well_Formed (Label_Start, I - 1) then
                  return False;
               end if;

               if I = Host'Last then
                  return False;
               end if;

               Label_Start := I + 1;
            elsif Ch not in '0' .. '9' then
               All_IPv4_Characters := False;
            end if;
         end;
      end loop;

      if not Label_Is_Well_Formed (Label_Start, Host'Last) then
         return False;
      end if;

      if All_IPv4_Characters and then Dot_Count = 3 then
         return IPv4_Literal_Is_Valid;
      end if;

      return True;
   end Host_Syntax_Is_Valid;

   ---------------------------------------------------------------------------
   --  Trust
   ---------------------------------------------------------------------------

   --  The operating system's trust store, taken apart once.
   --
   --  A snapshot is immutable and shareable by design, and building one means
   --  parsing every anchor the platform ships. Doing that per connection would
   --  make a connection pool pay for it per connection, which is the cost the
   --  old bridge avoided by keeping one OpenSSL context per process.
   Native_Anchors : aliased SSL.Trust.Snapshot;
   Native_Loaded  : Boolean := False;
   Native_Failed  : Boolean := False;

   protected Native_Guard is
      procedure Ensure (Ok : out Boolean);
   end Native_Guard;

   protected body Native_Guard is
      procedure Ensure (Ok : out Boolean) is
         Error : SSL.Errors.Error_Information;
      begin
         if not Native_Loaded and then not Native_Failed then
            SSL.Trust.Load_System_Anchors
              (Native_Anchors, SSL.Clocks.Current_UTC,
               SSL.Limits.Default_Limits, Error);
            if SSL.Errors.Is_Error (Error) then
               Native_Failed := True;
            else
               Native_Loaded := True;
            end if;
         end if;

         Ok := Native_Loaded;
      end Ensure;
   end Native_Guard;

   --  Read a whole PEM file.
   function Read_Text_File (Path : String) return String;

   function Read_Text_File (Path : String) return String is
      Handle : Ada.Text_IO.File_Type;
      Result : Ada.Strings.Unbounded.Unbounded_String;
   begin
      Ada.Text_IO.Open (Handle, Ada.Text_IO.In_File, Path, Form => "shared=no");
      while not Ada.Text_IO.End_Of_File (Handle) loop
         Ada.Strings.Unbounded.Append
           (Result, String'(Ada.Text_IO.Get_Line (Handle) & ASCII.LF));
      end loop;
      Ada.Text_IO.Close (Handle);
      return Ada.Strings.Unbounded.To_String (Result);
   exception
      when others =>
         if Ada.Text_IO.Is_Open (Handle) then
            Ada.Text_IO.Close (Handle);
         end if;
         return "";
   end Read_Text_File;

   --  Every PEM file in a directory, concatenated.
   --
   --  OpenSSL's CA_Directory is a hash-indexed directory: it looks up the one
   --  file whose name matches the issuer's hash. `ssllib` has no such
   --  mechanism and this loads every file in the directory as an anchor
   --  instead. The trust decision is the same -- the same certificates are
   --  trusted -- and the cost is proportional to the directory rather than to
   --  the chain. A directory with thousands of anchors is better served by a
   --  bundle in CA_File.
   function Read_Directory_Anchors (Path : String) return String;

   function Read_Directory_Anchors (Path : String) return String is
      Result : Ada.Strings.Unbounded.Unbounded_String;
      Search : Ada.Directories.Search_Type;
      Item   : Ada.Directories.Directory_Entry_Type;
   begin
      Ada.Directories.Start_Search
        (Search    => Search,
         Directory => Path,
         Pattern   => "",
         Filter    => [Ada.Directories.Ordinary_File => True, others => False]);

      while Ada.Directories.More_Entries (Search) loop
         Ada.Directories.Get_Next_Entry (Search, Item);
         Ada.Strings.Unbounded.Append
           (Result, Read_Text_File (Ada.Directories.Full_Name (Item)));
      end loop;

      Ada.Directories.End_Search (Search);
      return Ada.Strings.Unbounded.To_String (Result);
   exception
      when others =>
         return Ada.Strings.Unbounded.To_String (Result);
   end Read_Directory_Anchors;

   ---------------------------------------------------------------------------
   --  Building the policy
   ---------------------------------------------------------------------------

   --  Turn TLS_Options into an ssllib client configuration, and open the
   --  socket-independent parts of the state.
   --
   --  Everything that can fail before a socket exists fails here, which is
   --  what keeps a failed Open from leaving a half-built connection behind.
   function Prepare
     (State   : State_Access;
      Host    : String;
      Options : TLS_Options) return Http_Client.Errors.Result_Status;

   function Prepare
     (State   : State_Access;
      Host    : String;
      Options : TLS_Options) return Http_Client.Errors.Result_Status
   is
      use Ada.Strings.Unbounded;

      Builder : SSL.Configurations.Client_Builder;
      Error   : SSL.Errors.Error_Information;
      Ok      : Boolean;
      Ready   : Boolean;
   begin
      --  Verification cannot be turned off.
      --
      --  `ssllib` has no switch for it: not disabled by default, absent. The
      --  old bridge honoured this option by calling SSL_set_verify with
      --  SSL_VERIFY_NONE, and there is nothing to call here. Refusing is the
      --  honest answer -- a caller that asked for no verification and silently
      --  got verification would have a test that passes for the wrong reason,
      --  and one that silently got none would be worse.
      if Options.Disable_Certificate_Verification then
         return Http_Client.Errors.Unsupported_Feature;
      end if;

      SSL.Configurations.Secure_Client_Defaults (Builder);

      --  What to verify the presented certificate against.
      --
      --  A host is either a DNS name or an address literal, and the two are
      --  checked against different subjectAltName forms. `Parse` is the form
      --  that reports a refusal; the `Name` function raises, because it is for
      --  literals in program text and a host from a URI is not that.
      if SSL.Server_Names.Looks_Like_Address (Host) then
         declare
            Address : SSL.Server_Names.IP_Address;
         begin
            if not SSL.Server_Names.Parse_Address (Host, Address) then
               return Http_Client.Errors.Invalid_Request;
            end if;

            --  No SNI for an address, whatever the caller asked for: RFC 6066
            --  section 3 forbids one there, and `Set_Expected_Address` sends
            --  none by construction.
            SSL.Configurations.Set_Expected_Address (Builder, Address, Ok);
            if not Ok then
               return Http_Client.Errors.Invalid_Request;
            end if;
         end;

      else
         declare
            Name   : SSL.Server_Names.DNS_Name;
            Status : SSL.Server_Names.Name_Status;
         begin
            SSL.Server_Names.Parse (Host, Name, Status);
            if not SSL.Server_Names.Is_Present (Name) then
               return Http_Client.Errors.Invalid_Request;
            end if;

            SSL.Configurations.Set_Expected_Name (Builder, Name, Ok => Ok);
            if not Ok then
               return Http_Client.Errors.Invalid_Request;
            end if;

            SSL.Configurations.Set_Server_Name_Indication
              (Builder,
               (if Options.Send_SNI then Name else SSL.Server_Names.No_Name), Ok);
            if not Ok then
               return Http_Client.Errors.Invalid_Request;
            end if;
         end;
      end if;

      --  Trust: the caller's anchors when it named any, the platform's
      --  otherwise.
      if Length (Options.CA_File) > 0 or else Length (Options.CA_Directory) > 0 then
         declare
            Bundle : constant String :=
              (if Length (Options.CA_File) > 0
               then Read_Text_File (To_String (Options.CA_File)) else "")
              & (if Length (Options.CA_Directory) > 0
                 then Read_Directory_Anchors (To_String (Options.CA_Directory)) else "");
         begin
            if Bundle'Length = 0 then
               return Http_Client.Errors.CA_Store_Failed;
            end if;

            SSL.Trust.Load_Explicit_Anchors
              (State.Own_Anchors, Bundle, SSL.Clocks.Current_UTC,
               SSL.Limits.Default_Limits, Error);
            if SSL.Errors.Is_Error (Error) then
               return Http_Client.Errors.CA_Store_Failed;
            end if;

            State.Uses_Own := True;
            SSL.Configurations.Set_Anchors (Builder, State.Own_Anchors'Access, Ok);
         end;
      else
         Native_Guard.Ensure (Ready);
         if not Ready then
            return Http_Client.Errors.CA_Store_Failed;
         end if;
         SSL.Configurations.Set_Anchors (Builder, Native_Anchors'Access, Ok);
      end if;

      if not Ok then
         return Http_Client.Errors.CA_Store_Failed;
      end if;

      --  ALPN, from the HTTP/2 policy. `ALPN_Advertisement` already states the
      --  ordered list this crate offers for each mode, so the protocol names
      --  are not written down a second time here.
      declare
         Advertised : constant String :=
           Http_Client.HTTP2.ALPN_Advertisement (Options.HTTP2);
         Offered : SSL.ALPN.Protocol_List;
         First   : Positive := Advertised'First;
         One     : SSL.ALPN.Protocol_Name;
      begin
         for Index in Advertised'First .. Advertised'Last + 1 loop
            if Index > Advertised'Last or else Advertised (Index) = ',' then
               if Index > First then
                  if not SSL.ALPN.Make (Advertised (First .. Index - 1), One) then
                     return Http_Client.Errors.Internal_Error;
                  end if;
                  SSL.ALPN.Append (Offered, One, Ok);
                  if not Ok then
                     return Http_Client.Errors.Internal_Error;
                  end if;
               end if;
               First := Index + 1;
            end if;
         end loop;

         --  Required only when the caller requires it. `Offer_Optional` lets a
         --  server that selects nothing still complete, which is what
         --  HTTP2_Allowed and HTTP2_Disabled both mean here -- the check
         --  against what was actually selected happens after the handshake,
         --  where the caller's own policy decides.
         SSL.Configurations.Set_Application_Protocols
           (Builder, Offered,
            (if Options.HTTP2.Mode = Http_Client.HTTP2.HTTP2_Required
             then SSL.ALPN.Required else SSL.ALPN.Optional),
            Ok);
         if not Ok then
            return Http_Client.Errors.Internal_Error;
         end if;
      end;

      --  A client certificate, when the caller configured one.
      if Options.Client_Certificate.Enabled then
         declare
            Certificate : constant String :=
              Read_Text_File (To_String (Options.Client_Certificate.Certificate_File));
            Key : constant String :=
              Read_Text_File (To_String (Options.Client_Certificate.Private_Key_File));
         begin
            if Certificate'Length = 0 then
               return Http_Client.Errors.TLS_Client_Certificate_Load_Failed;
            end if;
            if Key'Length = 0 then
               return Http_Client.Errors.TLS_Client_Key_Load_Failed;
            end if;

            --  An encrypted private key is not supported. `ssllib` loads
            --  PKCS#8 through CryptoLib, which can decrypt one, but this
            --  transport has nowhere to put the passphrase that would not also
            --  put it in a diagnostic. Refused with the status that names the
            --  reason rather than attempted and mis-reported.
            if Options.Client_Certificate.Has_Passphrase
              or else Length (Options.Client_Certificate.Passphrase) > 0
            then
               return Http_Client.Errors.TLS_Client_Certificate_Unsupported;
            end if;

            SSL.Credentials.Load_PEM
              (State.Credential, Certificate, Key, SSL.Limits.Default_Limits, Error);
            if SSL.Errors.Is_Error (Error) then
               return Http_Client.Errors.TLS_Client_Key_Mismatch;
            end if;

            State.Has_Credential := True;
            SSL.Configurations.Set_Client_Credential
              (Builder, State.Credential'Access, Ok);
            if not Ok then
               return Http_Client.Errors.TLS_Client_Certificate_Configuration_Invalid;
            end if;
         end;
      end if;

      SSL.Configurations.Build (Builder, State.Policy, Error);
      if SSL.Errors.Is_Error (Error) then
         return Http_Client.Errors.Internal_Error;
      end if;

      return Http_Client.Errors.Ok;
   end Prepare;

   --  Run the handshake over the already-connected socket and record what it
   --  negotiated.
   function Handshake
     (State   : State_Access;
      Options : TLS_Options) return Http_Client.Errors.Result_Status;

   function Handshake
     (State   : State_Access;
      Options : TLS_Options) return Http_Client.Errors.Result_Status
   is
      Error : SSL.Errors.Error_Information;
   begin
      State.Medium.Socket := State.Socket'Access;
      State.Medium.Closed := False;

      SSL.Clients.Connect
        (Item   => State.Session,
         Config => State.Policy'Access,
         Medium => State.Medium'Unchecked_Access,
         Now    => SSL.Clocks.Current_UTC,
         Error  => Error);
      if SSL.Errors.Is_Error (Error) then
         return Http_Client.Errors.TLS_Handshake_Failed;
      end if;

      SSL.Blocking.Handshake
        (State.Session, SSL.Clocks.In_Milliseconds (Handshake_Timeout_MS), Error);
      if SSL.Errors.Is_Error (Error) then
         --  The category is what distinguishes "the peer is not who it said"
         --  from "the exchange went wrong", and the caller's statuses make the
         --  same distinction. Mapping through the category rather than the code
         --  keeps this from being a second copy of the error registry.
         case SSL.Errors.Category_Of (Error) is
            when SSL.Errors.Certificate | SSL.Errors.Revocation
               | SSL.Errors.Pinning =>
               return Http_Client.Errors.Certificate_Verification_Failed;
            when SSL.Errors.Identity =>
               return Http_Client.Errors.Hostname_Verification_Failed;
            when SSL.Errors.Deadline =>
               return Http_Client.Errors.Timeout;
            when others =>
               return Http_Client.Errors.TLS_Handshake_Failed;
         end case;
      end if;

      --  What it agreed to, recorded now: the accessors answer from here, and
      --  a closed connection still has to answer them.
      declare
         Facts : constant SSL.Connection_Metadata.Metadata :=
           SSL.Connections.Metadata_Of (State.Session);

         Version : constant String :=
           (if SSL.Connection_Metadata.Version (Facts) = SSL.Versions.TLS_1_3
            then "TLSv1.3" else "TLSv1.2");

         Suite : constant String :=
           SSL.Cipher_Suites.Image (SSL.Connection_Metadata.Cipher_Suite (Facts));
      begin
         State.Version_Last := Version'Length;
         State.Version_Text (1 .. Version'Length) := Version;

         State.Cipher_Last := Natural'Min (Suite'Length, State.Cipher_Text'Length);
         State.Cipher_Text (1 .. State.Cipher_Last) :=
           Suite (Suite'First .. Suite'First + State.Cipher_Last - 1);

         if SSL.Connection_Metadata.Has_Protocol (Facts) then
            State.Selected := Http_Client.HTTP2.Normalize_ALPN_Selected
              (SSL.ALPN.Image (SSL.Connection_Metadata.Protocol (Facts)));
         else
            State.Selected := Http_Client.HTTP2.Protocol_None;
         end if;
      end;

      --  And whether that is what the caller asked for. A connection that
      --  negotiated something the HTTP/2 policy forbids is closed rather than
      --  handed over, because the layer above would then be speaking the wrong
      --  protocol on a connection it believed was checked.
      return Http_Client.HTTP2.Selected_Status (Options.HTTP2, State.Selected);
   end Handshake;

   ---------------------------------------------------------------------------
   --  Lifecycle
   ---------------------------------------------------------------------------

   procedure Force_Close (Item : in out Connection);

   procedure Force_Close (Item : in out Connection) is
      Ignored : Http_Client.Errors.Result_Status;
   begin
      if Item.State /= null then
         if Item.Opened then
            declare
               Closing : SSL.Errors.Error_Information;
            begin
               --  An orderly close_notify, not just a closed socket. A peer
               --  that sees the connection end without one reports a
               --  truncation attack, correctly.
               SSL.Blocking.Shutdown
                 (Item.State.Session, SSL.Clocks.In_Milliseconds (2_000),
                  Closing, Await_Peer => False);
            end;
         end if;

         SSL.Connections.Wipe (Item.State.Session);
         SSL.Credentials.Wipe (Item.State.Credential);
         Ignored := Http_Client.Transports.TCP.Close (Item.State.Socket);
         Free (Item.State);
      end if;

      Item.Opened := False;
   end Force_Close;

   overriding procedure Finalize (Item : in out Connection) is
   begin
      Force_Close (Item);
   end Finalize;

   function Verification_Enabled_By_Default return Boolean is
   begin
      return True;
   end Verification_Enabled_By_Default;

   function Is_Open (Item : Connection) return Boolean is
   begin
      return Item.Opened and then Item.State /= null;
   end Is_Open;

   function Selected_ALPN (Item : Connection) return Http_Client.HTTP2.Selected_Protocol is
   begin
      if not Is_Open (Item) then
         return Http_Client.HTTP2.Protocol_None;
      end if;
      return Item.State.Selected;
   end Selected_ALPN;

   function TLS_Version (Item : Connection) return String is
   begin
      if not Is_Open (Item) then
         return "";
      end if;
      return Item.State.Version_Text (1 .. Item.State.Version_Last);
   end TLS_Version;

   function Cipher_Name (Item : Connection) return String is
   begin
      if not Is_Open (Item) then
         return "";
      end if;
      return Item.State.Cipher_Text (1 .. Item.State.Cipher_Last);
   end Cipher_Name;

   ---------------------------------------------------------------------------
   --  Opening
   ---------------------------------------------------------------------------

   --  Everything Open and its proxy variants share: validate, allocate, build
   --  the policy. The socket is connected by the caller, because that is the
   --  only part that differs between them.
   function Begin_Open
     (Item    : in out Connection;
      Host    : String;
      Port    : Http_Client.URI.TCP_Port;
      Options : TLS_Options) return Http_Client.Errors.Result_Status;

   function Begin_Open
     (Item    : in out Connection;
      Host    : String;
      Port    : Http_Client.URI.TCP_Port;
      Options : TLS_Options) return Http_Client.Errors.Result_Status
   is
      Status : Http_Client.Errors.Result_Status;
   begin
      --  The order of these checks is the documented one and is not
      --  incidental: a caller distinguishes a bad host from bad options from a
      --  credential that is not for this origin, and reordering them would
      --  change which status a call that is wrong in two ways reports.
      Force_Close (Item);

      if Host'Length = 0 then
         return Http_Client.Errors.Invalid_URI;
      end if;

      if Contains_NUL (Host) or else not Host_Syntax_Is_Valid (Host) then
         return Http_Client.Errors.Invalid_URI;
      end if;

      Status := Validate_Options (Options);
      if Status /= Http_Client.Errors.Ok then
         return Status;
      end if;

      --  A configured client certificate must be for this origin, checked
      --  before a socket is opened rather than after a handshake has started.
      if Http_Client.TLS.Client_Certificates.Is_Configured
           (Options.Client_Certificate)
        and then not Http_Client.TLS.Client_Certificates.Matches_Origin
                       (Credential => Options.Client_Certificate,
                        Scheme     => "https",
                        Host       => Host,
                        Port       => Port)
      then
         return Http_Client.Errors.TLS_Client_Certificate_Scope_Mismatch;
      end if;

      Item.State := new TLS_State;

      Status := Prepare (Item.State, Host, Options);
      if Status /= Http_Client.Errors.Ok then
         Free (Item.State);
         return Status;
      end if;

      return Http_Client.Errors.Ok;
   end Begin_Open;

   function Open
     (Item    : in out Connection;
      Host    : String;
      Port    : Http_Client.URI.TCP_Port;
      Options : TLS_Options := Default_TLS_Options)
      return Http_Client.Errors.Result_Status
   is
      Status : Http_Client.Errors.Result_Status;
   begin
      Status := Begin_Open (Item, Host, Port, Options);
      if Status /= Http_Client.Errors.Ok then
         return Status;
      end if;

      Status := Http_Client.Transports.TCP.Open
        (Item.State.Socket, Host, Port, Options.Timeouts);
      if Status /= Http_Client.Errors.Ok then
         Free (Item.State);
         return Status;
      end if;

      Status := Handshake (Item.State, Options);
      if Status /= Http_Client.Errors.Ok then
         Item.Opened := True;
         Force_Close (Item);
         return Status;
      end if;

      Item.Opened := True;
      return Http_Client.Errors.Ok;
   end Open;

   --  The CONNECT exchange, in Ada.
   --
   --  Bounded on purpose: a status line and headers up to a blank line, with a
   --  ceiling on both. A proxy that answers with an unbounded header block is
   --  a proxy this refuses rather than one it follows.
   function Tunnel_Through_HTTP_Proxy
     (Socket              : in out Http_Client.Transports.TCP.Connection;
      Host                : String;
      Port                : Http_Client.URI.TCP_Port;
      Proxy_Authorization : String) return Http_Client.Errors.Result_Status;

   function Tunnel_Through_HTTP_Proxy
     (Socket              : in out Http_Client.Transports.TCP.Connection;
      Host                : String;
      Port                : Http_Client.URI.TCP_Port;
      Proxy_Authorization : String) return Http_Client.Errors.Result_Status
   is
      Maximum_Response : constant := 8_192;

      function Port_Text return String;

      function Port_Text return String is
         Text : constant String := Http_Client.URI.TCP_Port'Image (Port);
      begin
         return Text (Text'First + 1 .. Text'Last);
      end Port_Text;

      --  An IPv6 literal is bracketed in an authority. RFC 3986 section 3.2.2
      --  requires it, and a proxy handed `::1:443` cannot tell the address
      --  from the port.
      Authority : constant String :=
        (if Http_Client.URI.Is_Valid_ASCII_Host (Host)
            and then Http_Client.URI.Kind_Of_ASCII_Host (Host) =
                     Http_Client.URI.IPv6_Literal
         then "[" & Host & "]:" & Port_Text
         else Host & ":" & Port_Text);

      Request : constant String :=
        "CONNECT " & Authority & " HTTP/1.1" & ASCII.CR & ASCII.LF
        & "Host: " & Authority & ASCII.CR & ASCII.LF
        & (if Proxy_Authorization'Length > 0
           then "Proxy-Authorization: " & Proxy_Authorization & ASCII.CR & ASCII.LF
           else "")
        & ASCII.CR & ASCII.LF;

      Status : Http_Client.Errors.Result_Status;
      Buffer : String (1 .. Maximum_Response);
      Used   : Natural := 0;
   begin
      Status := Http_Client.Transports.TCP.Write_All (Socket, Request);
      if Status /= Http_Client.Errors.Ok then
         return Http_Client.Errors.Proxy_Connection_Failed;
      end if;

      --  Read until the header terminator, and no further. Anything the proxy
      --  sends after it belongs to the tunnel and must not be consumed here:
      --  those octets are the server's first TLS record.
      loop
         declare
            Chunk : String (1 .. 1);
            Taken : Natural;
         begin
            exit when Used >= Buffer'Last;

            Status := Http_Client.Transports.TCP.Read_Some (Socket, Chunk, Taken);
            if Status /= Http_Client.Errors.Ok or else Taken = 0 then
               return Http_Client.Errors.Proxy_Tunnel_Failed;
            end if;

            Used := Used + 1;
            Buffer (Used) := Chunk (1);

            exit when Used >= 4
              and then Buffer (Used - 3 .. Used) =
                       ASCII.CR & ASCII.LF & ASCII.CR & ASCII.LF;
         end;
      end loop;

      if Used < 12 or else Buffer (1 .. 5) /= "HTTP/" then
         return Http_Client.Errors.Proxy_Tunnel_Failed;
      end if;

      --  A slice keeps the index range it was cut from, so this is spelled
      --  with 'First rather than 1.
      declare
         Code : constant String := Buffer (10 .. 12);
      begin
         if Code = "407" then
            return Http_Client.Errors.Proxy_Authentication_Required;
         end if;
         if Code (Code'First) /= '2' then
            return Http_Client.Errors.Proxy_Tunnel_Failed;
         end if;
      end;

      return Http_Client.Errors.Ok;
   end Tunnel_Through_HTTP_Proxy;

   function Open_Through_HTTP_Proxy
     (Item                : in out Connection;
      Host                : String;
      Port                : Http_Client.URI.TCP_Port;
      Proxy_Host          : String;
      Proxy_Port          : Http_Client.URI.TCP_Port;
      Proxy_Authorization : String := "";
      Options             : TLS_Options := Default_TLS_Options)
      return Http_Client.Errors.Result_Status
   is
      Status : Http_Client.Errors.Result_Status;
   begin
      Status := Begin_Open (Item, Host, Port, Options);
      if Status /= Http_Client.Errors.Ok then
         return Status;
      end if;

      if Proxy_Host'Length = 0
        or else Contains_NUL (Proxy_Host)
        or else not Host_Syntax_Is_Valid (Proxy_Host)
      then
         Free (Item.State);
         return Http_Client.Errors.Invalid_URI;
      end if;
      if Contains_NUL (Proxy_Authorization) then
         Free (Item.State);
         return Http_Client.Errors.Invalid_Request;
      end if;

      Status := Http_Client.Transports.TCP.Open
        (Item.State.Socket, Proxy_Host, Proxy_Port, Options.Timeouts);
      if Status /= Http_Client.Errors.Ok then
         Free (Item.State);
         return Http_Client.Errors.Proxy_Connection_Failed;
      end if;

      --  The origin's name and the origin's certificate: the proxy is a pipe
      --  and is never the peer this connection authenticates.
      Status := Tunnel_Through_HTTP_Proxy
        (Item.State.Socket, Host, Port, Proxy_Authorization);
      if Status /= Http_Client.Errors.Ok then
         Item.Opened := False;
         Force_Close (Item);
         return Status;
      end if;

      Status := Handshake (Item.State, Options);
      if Status /= Http_Client.Errors.Ok then
         Item.Opened := True;
         Force_Close (Item);
         return Status;
      end if;

      Item.Opened := True;
      return Http_Client.Errors.Ok;
   end Open_Through_HTTP_Proxy;

   function Open_Through_SOCKS_Proxy
     (Item    : in out Connection;
      Host    : String;
      Port    : Http_Client.URI.TCP_Port;
      Proxy   : Http_Client.Proxies.Proxy_Config;
      Options : TLS_Options := Default_TLS_Options)
      return Http_Client.Errors.Result_Status
   is
      Status : Http_Client.Errors.Result_Status;
   begin
      Status := Begin_Open (Item, Host, Port, Options);
      if Status /= Http_Client.Errors.Ok then
         return Status;
      end if;

      --  The SOCKS negotiation is this crate's own, in Ada, and it leaves the
      --  socket positioned as a raw byte tunnel to the origin -- which is
      --  exactly what a TLS handshake needs next.
      Status := Http_Client.Transports.SOCKS.Open_Tunnel
        (Connection  => Item.State.Socket,
         Proxy       => Proxy,
         Target_Host => Host,
         Target_Port => Port,
         Timeouts    => Options.Timeouts);
      if Status /= Http_Client.Errors.Ok then
         Item.Opened := False;
         Force_Close (Item);
         return Status;
      end if;

      Status := Handshake (Item.State, Options);
      if Status /= Http_Client.Errors.Ok then
         Item.Opened := True;
         Force_Close (Item);
         return Status;
      end if;

      Item.Opened := True;
      return Http_Client.Errors.Ok;
   end Open_Through_SOCKS_Proxy;

   function Open_URI
     (Item    : in out Connection;
      URI     : Http_Client.URI.URI_Reference;
      Options : TLS_Options := Default_TLS_Options)
      return Http_Client.Errors.Result_Status
   is
   begin
      Force_Close (Item);

      if not Http_Client.URI.Is_Parsed (URI) then
         return Http_Client.Errors.Invalid_URI;
      end if;

      if Http_Client.URI.Scheme (URI) /= "https" then
         return Http_Client.Errors.Unsupported_Feature;
      end if;

      return Open
        (Item    => Item,
         Host    => Http_Client.URI.Host (URI),
         Port    => Http_Client.URI.Effective_Port (URI),
         Options => Options);
   end Open_URI;

   ---------------------------------------------------------------------------
   --  Moving bytes
   ---------------------------------------------------------------------------

   function Write_All
     (Item : in out Connection;
      Data : String) return Http_Client.Errors.Result_Status
   is
      Cursor : Positive := Data'First;
      Error  : SSL.Errors.Error_Information;
      Status : SSL.Transports.Transport_Status;
   begin
      if not Is_Open (Item) then
         return Http_Client.Errors.Not_Connected;
      end if;

      if Data'Length = 0 then
         return Http_Client.Errors.Ok;
      end if;

      --  Output is drained rather than stepped.
      --
      --  `Step` moves both directions, and on a write that matters: it would
      --  read too, notice a peer that has already answered and closed, and
      --  report the missing close_notify as the truncation it is. That is the
      --  right answer for a read and the wrong one here -- a server is
      --  entitled to answer before a request body finishes, and an HTTP client
      --  that failed the write in that case would fail a legitimate exchange.
      --  The truncation is still reported, on the read where it means
      --  something.
      while Cursor <= Data'Last loop
         declare
            Span : constant Natural :=
              Natural'Min (Max_Bridge_IO, Data'Last - Cursor + 1);
            Octets   : SSL.Byte_Array (1 .. SSL.Byte_Index (Span));
            Accepted : SSL.Byte_Index;
         begin
            for Offset in 0 .. Span - 1 loop
               Octets (Octets'First + SSL.Byte_Index (Offset)) :=
                 SSL.Byte (Character'Pos (Data (Cursor + Offset)));
            end loop;

            SSL.Connections.Write_Available
              (Item.State.Session, Octets, Accepted, Error);
            if SSL.Errors.Is_Error (Error) then
               return Http_Client.Errors.Write_Failed;
            end if;

            Cursor := Cursor + Natural (Accepted);

            SSL.Connections.Pump_Output (Item.State.Session, Status, Error);
            if SSL.Errors.Is_Error (Error) then
               return Http_Client.Errors.Write_Failed;
            end if;

            --  A transport that took nothing and a queue that accepted nothing
            --  together mean no progress is possible. Saying so is better than
            --  spinning: the caller gets a failure it can act on rather than a
            --  connection that never returns.
            if Accepted = 0 and then Status /= SSL.Transports.Ok then
               return Http_Client.Errors.Write_Failed;
            end if;
         end;
      end loop;

      --  And the tail of the queue, so that returning means the octets have
      --  actually left rather than merely been accepted.
      while SSL.Connections.Ready (Item.State.Session).Wants_Transport_Write loop
         SSL.Connections.Pump_Output (Item.State.Session, Status, Error);
         if SSL.Errors.Is_Error (Error) then
            return Http_Client.Errors.Write_Failed;
         end if;
         exit when Status /= SSL.Transports.Ok;
      end loop;

      return Http_Client.Errors.Ok;
   end Write_All;

   --  One read, with an optional deadline. Both public read operations are
   --  this with a different number in them.
   function Read_Internal
     (Item       : in out Connection;
      Buffer     : out String;
      Count      : out Natural;
      Timeout_MS : Http_Client.Transports.TCP.Timeout_Milliseconds)
      return Http_Client.Errors.Result_Status;

   function Read_Internal
     (Item       : in out Connection;
      Buffer     : out String;
      Count      : out Natural;
      Timeout_MS : Http_Client.Transports.TCP.Timeout_Milliseconds)
      return Http_Client.Errors.Result_Status
   is
      Error : SSL.Errors.Error_Information;
      Taken : SSL.Byte_Index;
   begin
      Buffer := [others => ' '];
      Count := 0;

      if not Is_Open (Item) then
         return Http_Client.Errors.Not_Connected;
      end if;

      if Buffer'Length = 0 then
         return Http_Client.Errors.Ok;
      end if;

      declare
         Octets : SSL.Byte_Array (1 .. SSL.Byte_Index (Buffer'Length));
      begin
         SSL.Blocking.Read_Some
           (Item.State.Session, Octets, Taken,
            SSL.Clocks.In_Milliseconds
              (if Timeout_MS = 0 then Handshake_Timeout_MS else Natural (Timeout_MS)),
            Error);

         if SSL.Errors.Is_Error (Error) then
            if SSL.Connections.Peer_Closed (Item.State.Session) then
               return Http_Client.Errors.End_Of_Stream;
            end if;
            if SSL.Errors.Category_Of (Error) = SSL.Errors.Deadline then
               return Http_Client.Errors.Timeout;
            end if;
            return Http_Client.Errors.Read_Failed;
         end if;

         if Taken = 0 then
            if SSL.Connections.Peer_Closed (Item.State.Session) then
               return Http_Client.Errors.End_Of_Stream;
            end if;
            return Http_Client.Errors.Timeout;
         end if;

         Count := Natural (Taken);
         for Offset in 0 .. Count - 1 loop
            Buffer (Buffer'First + Offset) :=
              Character'Val (Natural (Octets (Octets'First + SSL.Byte_Index (Offset))));
         end loop;
      end;

      return Http_Client.Errors.Ok;
   end Read_Internal;

   function Read_Some
     (Item   : in out Connection;
      Buffer : out String;
      Count  : out Natural) return Http_Client.Errors.Result_Status
   is
   begin
      return Read_Internal (Item, Buffer, Count, 0);
   end Read_Some;

   function Read_Some_With_Timeout
     (Item       : in out Connection;
      Buffer     : out String;
      Count      : out Natural;
      Timeout_MS : Http_Client.Transports.TCP.Timeout_Milliseconds)
      return Http_Client.Errors.Result_Status
   is
   begin
      return Read_Internal (Item, Buffer, Count, Timeout_MS);
   end Read_Some_With_Timeout;

   function Close
     (Item : in out Connection) return Http_Client.Errors.Result_Status
   is
   begin
      Force_Close (Item);
      return Http_Client.Errors.Ok;
   end Close;

end Http_Client.Transports.TLS;
