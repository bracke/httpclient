with Http_Client.Types;

private package Http_Client.Status_Rules is
   --  Internal status-code rules shared by the paths that must agree on them.
   --  Connection reuse and response decompression both have to know which
   --  responses carry no body; keeping one copy stops the two from drifting.

   function No_Body_Status (Code : Http_Client.Types.Status_Code) return Boolean is
     (Code <= 199 or else Code in 204 | 205 | 304);
   --  True for responses that RFC 9110 defines as carrying no message body:
   --  1xx informational, 204 No Content, 205 Reset Content, 304 Not Modified.
   --  The 1xx test needs no lower bound -- Status_Code starts at 100.

end Http_Client.Status_Rules;
