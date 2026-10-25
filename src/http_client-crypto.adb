with Ada.Streams;
with Ada.Streams.Stream_IO;

with CryptoLib.Ciphers;
with CryptoLib.Errors;
with CryptoLib.Hashes;
with CryptoLib.Macs;
with CryptoLib.Random;

package body Http_Client.Crypto is
   use Ada.Strings.Unbounded;
   use type Ada.Streams.Stream_Element_Offset;
   use type CryptoLib.Errors.Status;

   --  CryptoLib, not OpenSSL.
   --
   --  This layer used to be a C bridge over OpenSSL's EVP interface. It is now
   --  Ada over CryptoLib, which this crate already depends on, and the C file
   --  is gone. Nothing about the formats changed: the same AES-256-GCM, the
   --  same PBKDF2-HMAC-SHA256, the same digests, so a cache written by the old
   --  code is readable by this one.
   --
   --  CryptoLib names its GCM algorithms after the SSH cipher identifiers,
   --  which is where they came from. `Seal_AEAD` and `Open_AEAD` are the
   --  general-purpose pair -- no SSH packet framing, no cleartext length
   --  prefix, and the caller's associated data authenticated.
   AES_256_GCM_Name : constant String := "aes256-gcm@openssh.com";

   ---------------------------------------------------------------------------
   --  Between Ada strings and octet arrays
   ---------------------------------------------------------------------------

   function To_Octets (Value : String) return Ada.Streams.Stream_Element_Array;

   function To_Octets (Value : String) return Ada.Streams.Stream_Element_Array is
      Result : Ada.Streams.Stream_Element_Array
        (1 .. Ada.Streams.Stream_Element_Offset (Value'Length));
   begin
      for Index in Value'Range loop
         Result (Ada.Streams.Stream_Element_Offset (Index - Value'First) + 1) :=
           Ada.Streams.Stream_Element (Character'Pos (Value (Index)));
      end loop;
      return Result;
   end To_Octets;

   function To_Text (Value : Ada.Streams.Stream_Element_Array) return String;

   function To_Text (Value : Ada.Streams.Stream_Element_Array) return String is
      Result : String (1 .. Natural (Value'Length));
   begin
      for Index in Value'Range loop
         Result (Natural (Index - Value'First) + 1) :=
           Character'Val (Natural (Value (Index)));
      end loop;
      return Result;
   end To_Text;

   function Hex_Of (Value : Ada.Streams.Stream_Element_Array) return String;

   function Hex_Of (Value : Ada.Streams.Stream_Element_Array) return String is
      Digits_Text : constant String := "0123456789abcdef";
      Result      : String (1 .. 2 * Natural (Value'Length));
      Cursor      : Natural := 0;
   begin
      for Octet of Value loop
         Result (Cursor + 1) := Digits_Text (Natural (Octet) / 16 + 1);
         Result (Cursor + 2) := Digits_Text (Natural (Octet) mod 16 + 1);
         Cursor := Cursor + 2;
      end loop;
      return Result;
   end Hex_Of;

   ---------------------------------------------------------------------------
   --  Randomness
   ---------------------------------------------------------------------------

   function Random_Bytes
     (Count : Natural;
      Bytes : out Ada.Strings.Unbounded.Unbounded_String)
      return Http_Client.Errors.Result_Status
   is
      Source : CryptoLib.Random.Random_Source;
      Buffer : Ada.Streams.Stream_Element_Array
        (1 .. Ada.Streams.Stream_Element_Offset (Count)) := [others => 0];
      Status : CryptoLib.Errors.Status;
   begin
      Bytes := Null_Unbounded_String;

      --  A request for no random octets is a caller mistake rather than a
      --  trivially satisfied request: nothing sensible asks for a zero-length
      --  nonce, and returning an empty string would let one be used as if it
      --  were a nonce.
      if Count = 0 then
         return Http_Client.Errors.Invalid_Configuration;
      end if;

      --  The operating system's entropy, reached through CryptoLib. This crate
      --  does not read /dev/urandom or call getrandom itself: whose job that is
      --  is a decision made once, in one place.
      CryptoLib.Random.Initialize_Production (Source);
      Status := CryptoLib.Random.Fill (Source, Buffer);
      if Status /= CryptoLib.Errors.Ok then
         return Http_Client.Errors.Internal_Error;
      end if;

      Bytes := To_Unbounded_String (To_Text (Buffer));
      return Http_Client.Errors.Ok;
   end Random_Bytes;

   ---------------------------------------------------------------------------
   --  AES-256-GCM
   ---------------------------------------------------------------------------

   function AES_256_GCM_Encrypt
     (Key        : String;
      Nonce      : String;
      Associated : String;
      Plaintext  : String;
      Ciphertext : out Ada.Strings.Unbounded.Unbounded_String;
      Tag        : out Ada.Strings.Unbounded.Unbounded_String)
      return Http_Client.Errors.Result_Status
   is
      Tag_Length : constant Ada.Streams.Stream_Element_Offset :=
        Ada.Streams.Stream_Element_Offset (AES_256_GCM_Tag_Length);

      Sealed : Ada.Streams.Stream_Element_Array
        (1 .. Ada.Streams.Stream_Element_Offset (Plaintext'Length) + Tag_Length) :=
          [others => 0];
      Status : CryptoLib.Errors.Status;
   begin
      Ciphertext := Null_Unbounded_String;
      Tag := Null_Unbounded_String;

      if Key'Length /= AES_256_GCM_Key_Length
        or else Nonce'Length /= AES_256_GCM_Nonce_Length
      then
         return Http_Client.Errors.Cache_Key_Invalid;
      end if;

      Status := CryptoLib.Ciphers.Seal_AEAD
        (Algorithm_Name  => AES_256_GCM_Name,
         Key_Data        => To_Octets (Key),
         IV_Data         => To_Octets (Nonce),
         Associated_Data => To_Octets (Associated),
         Plain_Packet    => To_Octets (Plaintext),
         Wire_Packet     => Sealed);
      if Status /= CryptoLib.Errors.Ok then
         return Http_Client.Errors.Internal_Error;
      end if;

      --  The sealed form is ciphertext then tag; this interface hands them
      --  back separately, which is how the cache format stores them.
      Ciphertext :=
        To_Unbounded_String (To_Text (Sealed (Sealed'First .. Sealed'Last - Tag_Length)));
      Tag :=
        To_Unbounded_String (To_Text (Sealed (Sealed'Last - Tag_Length + 1 .. Sealed'Last)));
      return Http_Client.Errors.Ok;
   end AES_256_GCM_Encrypt;

   function AES_256_GCM_Decrypt
     (Key        : String;
      Nonce      : String;
      Associated : String;
      Ciphertext : String;
      Tag        : String;
      Plaintext  : out Ada.Strings.Unbounded.Unbounded_String)
      return Http_Client.Errors.Result_Status
   is
      Sealed : constant String := Ciphertext & Tag;

      Opened : Ada.Streams.Stream_Element_Array
        (1 .. Ada.Streams.Stream_Element_Offset (Ciphertext'Length)) := [others => 0];
      Status : CryptoLib.Errors.Status;
   begin
      Plaintext := Null_Unbounded_String;

      if Key'Length /= AES_256_GCM_Key_Length
        or else Nonce'Length /= AES_256_GCM_Nonce_Length
        or else Tag'Length /= AES_256_GCM_Tag_Length
      then
         return Http_Client.Errors.Cache_Key_Invalid;
      end if;

      Status := CryptoLib.Ciphers.Open_AEAD
        (Algorithm_Name  => AES_256_GCM_Name,
         Key_Data        => To_Octets (Key),
         IV_Data         => To_Octets (Nonce),
         Associated_Data => To_Octets (Associated),
         Wire_Packet     => To_Octets (Sealed),
         Plain_Packet    => Opened);
      if Status /= CryptoLib.Errors.Ok then
         --  A tag that does not verify and a malformed input are the same
         --  answer on purpose: distinguishing them would tell an attacker
         --  which of the two they achieved, and no plaintext is produced for
         --  either.
         return Http_Client.Errors.Cache_Authentication_Failed;
      end if;

      Plaintext := To_Unbounded_String (To_Text (Opened));
      return Http_Client.Errors.Ok;
   end AES_256_GCM_Decrypt;

   ---------------------------------------------------------------------------
   --  Digests
   ---------------------------------------------------------------------------

   function Digest_MD5_Hex (Input : String) return String is
   begin
      return Hex_Of
        (Ada.Streams.Stream_Element_Array (CryptoLib.Hashes.MD5 (To_Octets (Input))));
   end Digest_MD5_Hex;

   function Digest_SHA256_Hex (Input : String) return String is
   begin
      return Hex_Of
        (Ada.Streams.Stream_Element_Array (CryptoLib.Hashes.SHA256 (To_Octets (Input))));
   end Digest_SHA256_Hex;

   function Digest_File_SHA256_Hex (Path : String) return String is
      package Streams_IO renames Ada.Streams.Stream_IO;

      Handle  : Streams_IO.File_Type;
      Context : CryptoLib.Hashes.SHA256_Context;
      Chunk   : Ada.Streams.Stream_Element_Array (1 .. 65_536);
      Last    : Ada.Streams.Stream_Element_Offset;
   begin
      CryptoLib.Hashes.Initialize_SHA256 (Context);

      --  Bounded reads, as before: a digest of a file this crate did not
      --  choose the size of must not need the file's size in memory.
      Streams_IO.Open (Handle, Streams_IO.In_File, Path, Form => "shared=no");
      loop
         Streams_IO.Read (Handle, Chunk, Last);
         exit when Last < Chunk'First;
         CryptoLib.Hashes.Update (Context, Chunk (Chunk'First .. Last));
         exit when Last < Chunk'Last;
      end loop;
      Streams_IO.Close (Handle);

      return Hex_Of
        (Ada.Streams.Stream_Element_Array (CryptoLib.Hashes.Finalize (Context)));
   exception
      when others =>
         if Streams_IO.Is_Open (Handle) then
            Streams_IO.Close (Handle);
         end if;
         return "";
   end Digest_File_SHA256_Hex;

   ---------------------------------------------------------------------------
   --  Key derivation
   ---------------------------------------------------------------------------

   function PBKDF2_HMAC_SHA256
     (Password   : String;
      Salt       : String;
      Iterations : Positive;
      Key        : out Ada.Strings.Unbounded.Unbounded_String)
      return Http_Client.Errors.Result_Status
   is
   begin
      Key := Null_Unbounded_String;

      --  The bounds are this crate's policy, not the primitive's: an empty
      --  password, a short salt, or an iteration count below ten thousand each
      --  produce a key that is derivable faster than it should be. They are
      --  checked here rather than relied on from the implementation, because a
      --  primitive that happily derives from nothing is doing what it was
      --  asked.
      if Password'Length = 0
        or else Salt'Length < 16
        or else Iterations < 10_000
      then
         return Http_Client.Errors.Invalid_Configuration;
      end if;

      declare
         Derived : constant Ada.Streams.Stream_Element_Array :=
           CryptoLib.Macs.PBKDF2_HMAC_SHA256
             (Password_Data => To_Octets (Password),
              Salt_Data     => To_Octets (Salt),
              Iterations    => Iterations,
              Output_Length => AES_256_GCM_Key_Length);
      begin
         if Derived'Length /= AES_256_GCM_Key_Length then
            return Http_Client.Errors.Internal_Error;
         end if;

         Key := To_Unbounded_String (To_Text (Derived));
         return Http_Client.Errors.Ok;
      end;
   exception
      when others =>
         Key := Null_Unbounded_String;
         return Http_Client.Errors.Internal_Error;
   end PBKDF2_HMAC_SHA256;

end Http_Client.Crypto;
