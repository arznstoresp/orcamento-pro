-- Fotos dos produtos: ver continua público (o bucket é público e as telas usam a URL da foto).
-- Enviar, trocar e apagar passam a exigir login de quem tem acesso àqueles dados (dono ou equipe).
-- A pasta é a mesma calculada em _uploadFotoStorage (index.html): orcpro/<16 primeiros caracteres do base64 da chave>/...
drop policy if exists fotos_produtos_envio on storage.objects;
create policy fotos_produtos_dono_equipe on storage.objects
  for all to authenticated
  using (bucket_id = 'fotos-produtos' and (storage.foldername(name))[1] = 'orcpro' and (storage.foldername(name))[2] in (
    select left(regexp_replace(encode(convert_to(c, 'UTF8'), 'base64'), '[^a-zA-Z0-9]', '', 'g'), 16)
    from public.orcpro_chaves_permitidas() c))
  with check (bucket_id = 'fotos-produtos' and (storage.foldername(name))[1] = 'orcpro' and (storage.foldername(name))[2] in (
    select left(regexp_replace(encode(convert_to(c, 'UTF8'), 'base64'), '[^a-zA-Z0-9]', '', 'g'), 16)
    from public.orcpro_chaves_permitidas() c));
