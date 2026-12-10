# Resonance Core público — rota real para o teste do Rafa

Objetivo do teste: Rafa cria conta, adiciona a música da banda dele à fila e ela toca na rádio que o Marcos está ouvindo. Marcos é o único ADM master (parar rádio, pular, remover faixa, proibir usuário de publicar). Usuário comum só cria/exporta/publica; não configura raiz nem ordem da fila (garantido por RLS no banco, não só escondendo botão).

## Por que não sai direto do Muse
O app atual (`criacao-de-letras`) é fullstack/server-backed e não gera link público. Versão estática sozinha perde contas, biblioteca e fila compartilhada. Logo: frontend estático público + backend compartilhado separado.

## Rota recomendada (grátis, sem cartão)
1. **Backend: Supabase Free** — Auth + Postgres + Storage + Realtime num lugar só.
   Limites pesquisados em 08/12/2026 (reconfirmar na página oficial ao criar): 500 MB de banco, **1 GB de arquivos**, upload máx. 50 MB/arquivo (limitamos a 20 MB/faixa no bucket), 5 GB de egress/mês, 50 mil usuários ativos/mês, projeto pausa após ~1 semana sem atividade.
   Conta prática: 1 GB ≈ 200 faixas de 5 MB; 5 GB de egress ≈ 1.000 reproduções de 5 MB. Sobra pro teste; aperta se virar produto.
2. **Frontend: GitHub Pages** (conta Mnomadesign já conectada) ou Cloudflare Pages/Netlify.
   - GitHub: a integração atual não cria repositório novo (só existe `star-of-chaos-app`, de outro projeto — não sobrescrever).
   - Netlify Free virou sistema de créditos (300/mês ≈ 15 GB de banda se tudo for banda) e o Drop anônimo expira — serve pra teste rápido, não pra ficar no ar.
   - Vercel/Lovable: conectores existem, mas **não estão conectados** (verificado 08/12/2026).
   - Firebase Spark: Firestore/Hosting grátis, mas Cloud Storage exige plano Blaze (cartão) — fora, porque a regra é não gastar.
   - Cloudflare (Pages+Workers+D1+R2) é o free mais generoso (R2 10 GB sem egress), mas exige conta nova e auth teria que ser construída na mão; fica como rota de escala, não a mais rápida pro teste.

## O que já está preparado nesta pasta
- `schema.sql` — tabelas `profiles` (role user/admin, can_publish), `tracks` (fila), `radio_state` (faixa atual/início), policies RLS, bucket `radio-audio` (20 MB/faixa), Realtime. Rodar inteiro no SQL Editor do Supabase.
- `index.html` — fatia de teste da rádio: conta, enviar música pra fila, fila ao vivo, player sincronizado pelo `started_at`, botões de ADM (parar/ligar, pular, remover, proibir/liberar autor) visíveis só pra admin e barrados no banco pros demais.
- `config.example.js` — onde entram Project URL + anon key (pública; nunca a service_role).

Isto é a **fatia rádio** para provar o teste do Rafa, não o app inteiro portado. Biblioteca/criação continuam no app do Muse até a portagem completa ser aprovada e conferida seção a seção.

## Passo mínimo que só o Marcos pode fazer
1. Criar conta/projeto grátis no Supabase (login com GitHub serve) e rodar o `schema.sql` no SQL Editor.
2. Copiar Project URL + anon public key (Settings → API) e mandar pra Resonance preencher o `config.js` — ou colar direto no arquivo.
3. Criar um repositório vazio público no GitHub (ex.: `resonance-core-radio`) e liberar ele na instalação do app Muse no GitHub, para a Resonance subir os arquivos e ativar o Pages. Alternativa: conectar a Vercel pelo link de autorização do conector.
4. Criar a própria conta no site publicado **antes** de mandar pro Rafa; depois rodar o UPDATE comentado no fim do `schema.sql` com o e-mail dele para virar o único ADM master.

## Teste de aceite (não declarar pronto antes)
1. Marcos abre o link público, entra como ADM, liga a rádio.
2. Rafa abre o mesmo link em outro aparelho, cria conta, envia a música da banda.
3. A faixa aparece na fila dos dois sem recarregar; Marcos pula pra ela e ela toca nos dois (sincronia aproximada pelo relógio do servidor).
4. Marcos testa parar a rádio, remover uma faixa e proibir um usuário de publicar; usuário comum não consegue fazer nada disso nem chamando a API direto.
