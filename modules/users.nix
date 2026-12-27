# ==============================================================================
# Users
# ==============================================================================

{ config, ... }:

{
  users = {
    mutableUsers = false; # https://github.com/NixOS/nixpkgs/issues/95778

    users = {
      root = {
        hashedPasswordFile = config.sops.secrets.root_password.path;

        openssh.authorizedKeys.keys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIoqi3O0lsZ/4eZfwt39yUxInELGG91ucSaF4d+fUKhU hutao@hutao-desktop"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBAfw4ZR3O194CT9VNVMVv29DK1gaKCwxQp0CQRJwaSQ ivan@work-laptop"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJLLFqxc1Ihd4j676fikI7LH7WjXlEFkEr2g+d3090Rg hutao@hutao-laptop"
          "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAIoQDsCoY8aqGmykyc8Y0v2GjMoKB79TD52SQspzxS/PFRMhJUwcInDuw/eZVp1w41YGdFZkwSm9rLUUq6j8Yz0zTaSK/blBLcyZQ4tg/VCIbCJzwxNjU87ZRejhxfN6ERHYbmHYYszUB9Jw6B2SV4BaRrbnirvQ1xviyRAShy7S16eoVPl0u9O3rcwQujYLTiWT0KLyK49UTGDhktE2Q/jor2D/JNRT65WzTC6NxG9zxUwd4pEvdIl1TlxsAYpsZFkJr/ustfgB0mfgSfF6DgSVTWCqD1BK90Hcfiuxgbhtb43I0hYEEF12+z2qte9Ualsn4tqVqjZ+SJEM6avETxDuQSJ3SKSjCZUTvRz94F+knBih0hXtJfKzGNgh/xDDWRwYjAuIAsxOOHicrsjBes+C+J5RbGAKkj1/+bUf7Y9yQ0/j8dYlteTK3rk/0Jh2wqfZdOjSFzytZ0xxDuJ0a6zzdBPzdhEZ72DRoceKdih9JP0mzNZDeX0xqdX54wSRBORsnFet2E6DNN4SUN1wEJ8u/XRKzi/IDBndZLnPR8qoGygwJHpUus5oaq6F0XaW4oe2y80VDlbbOuq7zUO7LRKfWd+1jJCKnfFMkSFVbNzm7n0sSvkgDXAW+8VZ/27xVwsVDvLqEAAQTUT//0Em/nCf1RjYcMfVMqaLZekfLic/1oQPekB4CDYYjx3WkHIkHacn2aJV9lNlc+MZ/1OyWLCQmajMsq/9HUABYXFNaX3EOgK/TPaG2U/EF+++Am9iMUokaiYiAK4G8HCPnWaT5G1SxwSJUsI8D0heQnLyccUsKc77TMr93TLO3JLJUf1kc5O6Pb6aUViyi/HOed4zt0qvuewrXbDub0m3Hji6A+RnH/ozd0H4mJevaA4QSk+RqEJTEgcwOQmEhtxFd1sRj9iSs190zwap2eHiVXnz0mWdh1ohkZB4V2sSAsnHhoCzyFp1BzjMqc8G+JmmYzpiO/xgvwVKYo/wf77HS+ZFFTDRqhzjSjlLN1XiaywKEcglb3pYlJsSNKwifXoDzZDNl29VBWzNAlg1igIIeW/+K3GNIqxjXuIa7pUk4ZIm18pb8DJsIF+CCHJxx5PhebM0rxcUKmaWp+QA8s5oNVh5rqTlRYVDe9mrJJC5AvUN5NK0IQ4KDPeMJ3zpGvZaWT9JE6ohf8KB71BhPnsseK3xz82Qn6RHypuaGPc5YZl78F6E7XLvQo7fyoRPTcJp1ZoEIj1FtGvb05TylAsieyVr67W8kiEShRDlIY4DaQWUu2f5NxIUwExOvUuUv7dzpoSdVj52xDaecPiGpryiXxL5rmmxZXsDtHnqVSpdIg4p1uNO1PVI2tamQAZ7EFgHY+M+w6/W5rTFMyJekAwhzkj1vWQb50qsrQm4ibXjITvuiMM+urj+LE1vVcuVF58b/foI5Ab8i/2ylRNFua/FHkFOVTHNL92pH/UxtqMOmQPwQDzgixXkigLMpNPoA27dmm1lLz4t7TrwugxpAtvX9b5d38XqHXDPRArF48qiX9f5CFUpBSSysw6Q6fyVJEqhGuSlkWWMnQdxcnr0t7wXo7CymOABvplnsIZucll4esKrBlFdCgl4U//ZlajxY77F7l/jQlYVp5/olmeVCYiMxgo6z/wjnglUqovjjOFQT5oEfGHlsuTmqDwldgNoW8wyJbwITEqQEdPeLxpzRWwOl1Ec36Jd+PevHqpZj+jaGFCbhJSncmz4Ym7X1IXsDrcfws4XyRZKeJciolvafUhG5zRTa5n8mYu/y1bzyXuheg0Jnd1Ha hutao@hutao-laptop"
        ];
      };
      hutao = {
        isNormalUser = true;
        extraGroups = [ "wheel" ];

        hashedPasswordFile = config.sops.secrets.user_password.path;

        openssh.authorizedKeys.keys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIoqi3O0lsZ/4eZfwt39yUxInELGG91ucSaF4d+fUKhU hutao@hutao-desktop"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBAfw4ZR3O194CT9VNVMVv29DK1gaKCwxQp0CQRJwaSQ ivan@work-laptop"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJLLFqxc1Ihd4j676fikI7LH7WjXlEFkEr2g+d3090Rg hutao@hutao-laptop"
          "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAIoQDsCoY8aqGmykyc8Y0v2GjMoKB79TD52SQspzxS/PFRMhJUwcInDuw/eZVp1w41YGdFZkwSm9rLUUq6j8Yz0zTaSK/blBLcyZQ4tg/VCIbCJzwxNjU87ZRejhxfN6ERHYbmHYYszUB9Jw6B2SV4BaRrbnirvQ1xviyRAShy7S16eoVPl0u9O3rcwQujYLTiWT0KLyK49UTGDhktE2Q/jor2D/JNRT65WzTC6NxG9zxUwd4pEvdIl1TlxsAYpsZFkJr/ustfgB0mfgSfF6DgSVTWCqD1BK90Hcfiuxgbhtb43I0hYEEF12+z2qte9Ualsn4tqVqjZ+SJEM6avETxDuQSJ3SKSjCZUTvRz94F+knBih0hXtJfKzGNgh/xDDWRwYjAuIAsxOOHicrsjBes+C+J5RbGAKkj1/+bUf7Y9yQ0/j8dYlteTK3rk/0Jh2wqfZdOjSFzytZ0xxDuJ0a6zzdBPzdhEZ72DRoceKdih9JP0mzNZDeX0xqdX54wSRBORsnFet2E6DNN4SUN1wEJ8u/XRKzi/IDBndZLnPR8qoGygwJHpUus5oaq6F0XaW4oe2y80VDlbbOuq7zUO7LRKfWd+1jJCKnfFMkSFVbNzm7n0sSvkgDXAW+8VZ/27xVwsVDvLqEAAQTUT//0Em/nCf1RjYcMfVMqaLZekfLic/1oQPekB4CDYYjx3WkHIkHacn2aJV9lNlc+MZ/1OyWLCQmajMsq/9HUABYXFNaX3EOgK/TPaG2U/EF+++Am9iMUokaiYiAK4G8HCPnWaT5G1SxwSJUsI8D0heQnLyccUsKc77TMr93TLO3JLJUf1kc5O6Pb6aUViyi/HOed4zt0qvuewrXbDub0m3Hji6A+RnH/ozd0H4mJevaA4QSk+RqEJTEgcwOQmEhtxFd1sRj9iSs190zwap2eHiVXnz0mWdh1ohkZB4V2sSAsnHhoCzyFp1BzjMqc8G+JmmYzpiO/xgvwVKYo/wf77HS+ZFFTDRqhzjSjlLN1XiaywKEcglb3pYlJsSNKwifXoDzZDNl29VBWzNAlg1igIIeW/+K3GNIqxjXuIa7pUk4ZIm18pb8DJsIF+CCHJxx5PhebM0rxcUKmaWp+QA8s5oNVh5rqTlRYVDe9mrJJC5AvUN5NK0IQ4KDPeMJ3zpGvZaWT9JE6ohf8KB71BhPnsseK3xz82Qn6RHypuaGPc5YZl78F6E7XLvQo7fyoRPTcJp1ZoEIj1FtGvb05TylAsieyVr67W8kiEShRDlIY4DaQWUu2f5NxIUwExOvUuUv7dzpoSdVj52xDaecPiGpryiXxL5rmmxZXsDtHnqVSpdIg4p1uNO1PVI2tamQAZ7EFgHY+M+w6/W5rTFMyJekAwhzkj1vWQb50qsrQm4ibXjITvuiMM+urj+LE1vVcuVF58b/foI5Ab8i/2ylRNFua/FHkFOVTHNL92pH/UxtqMOmQPwQDzgixXkigLMpNPoA27dmm1lLz4t7TrwugxpAtvX9b5d38XqHXDPRArF48qiX9f5CFUpBSSysw6Q6fyVJEqhGuSlkWWMnQdxcnr0t7wXo7CymOABvplnsIZucll4esKrBlFdCgl4U//ZlajxY77F7l/jQlYVp5/olmeVCYiMxgo6z/wjnglUqovjjOFQT5oEfGHlsuTmqDwldgNoW8wyJbwITEqQEdPeLxpzRWwOl1Ec36Jd+PevHqpZj+jaGFCbhJSncmz4Ym7X1IXsDrcfws4XyRZKeJciolvafUhG5zRTa5n8mYu/y1bzyXuheg0Jnd1Ha hutao@hutao-laptop"
        ];
      };
    };
  };
}
