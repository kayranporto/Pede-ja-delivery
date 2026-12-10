# Android / Google Play — preparação do PedeJá

**Data da inspeção:** 10/12/2026  
**Branch de trabalho:** `feature/android-play-store-twa`  
**Escopo:** preparação Android sem alterar `main`, produção ou Supabase.

## 1. Estratégia

Manter o frontend web e o backend Supabase existentes e empacotar o PWA como Android por meio de **Trusted Web Activity (TWA)**, usando Bubblewrap. Essa abordagem reaproveita o site e permite uma experiência em tela cheia quando a associação Digital Asset Links estiver verificada.

Referências técnicas:
- Bubblewrap: https://github.com/GoogleChromeLabs/bubblewrap
- TWA / Digital Asset Links: https://developer.chrome.com/docs/android/trusted-web-activity/android-for-web-devs
- Política de API-alvo do Google Play: https://support.google.com/googleplay/android-developer/answer/11926878
- Testes para contas pessoais novas: https://support.google.com/googleplay/android-developer/answer/14151465

## 2. Estado encontrado no repositório

| Item | Evidência | Estado |
|---|---|---|
| Web App Manifest | `manifest.webmanifest` | Existe |
| Service Worker | `sw.js` | Existe |
| Registro do Service Worker | `js/core/site-enhancements.js` | Existe |
| Cache offline e tela offline | `sw.js`, `offline.html` | Implementados |
| Atualização do PWA | `js/core/site-enhancements.js` | Implementada |
| Notificações Web Push | `sw.js`, `js/core/notifications.js` | Estrutura existente; validar no Android |
| Ícone raster 192×192 | Manifest atual usa somente `assets/favicon.svg` | Pendente |
| Ícone raster 512×512 | Manifest atual usa somente `assets/favicon.svg` | Pendente |
| Projeto Android / Bubblewrap | Nenhuma pasta Android ou configuração TWA encontrada na árvore inspecionada | Pendente |
| Digital Asset Links | Nenhum `.well-known/assetlinks.json` encontrado | Pendente |
| AAB de publicação | Nenhum pacote Android encontrado | Pendente |

O manifesto atual já define nome, idioma, modo `standalone`, escopo relativo, atalhos e cor de tema. O Service Worker tem estratégia de cache, fallback offline, atualização e eventos de push.

## 3. Bloqueio de domínio — resolver antes de gerar a TWA final

O workflow `.github/workflows/pages.yml` publica este repositório como **GitHub Pages de projeto**. O endereço esperado é:

`https://kayranporto.github.io/Pede-ja-delivery/`

Em um GitHub Pages de projeto, um arquivo adicionado ao repositório em `.well-known/assetlinks.json` fica sob o caminho do projeto, e não necessariamente na raiz da origem `https://kayranporto.github.io/.well-known/assetlinks.json`. A verificação TWA exige o arquivo Digital Asset Links no caminho raiz do domínio.

Há referências de hospedagem conflitantes no próprio repositório: a documentação operacional identifica `https://site-delivery-42.vercel.app` como produção primária; o fluxo do GitHub Pages publica uma URL de projeto; e a tag canonical de `index.html` aponta para `https://kayranporto.github.io/site-delivery-4.2/`. A URL de recuperação de senha inclui ainda o caminho `/Pede-ja-delivery/`.

**Não gerar um assetlinks fictício nem declarar TWA verificada sem testar a URL HTTP pública.** Antes da geração final do app, fixar uma única origem HTTPS que possa servir `/.well-known/assetlinks.json`. Opções técnicas:
1. Usar a origem de produção Vercel já existente como origem do TWA, mantendo documentada a decisão sobre o endereço oficial do site.
2. Configurar uma origem GitHub Pages no nível do domínio (site de usuário/organização) que sirva o arquivo na raiz e hospede ou encaminhe o PedeJá.
3. Usar um domínio próprio no futuro, caso seja decidido registrar um.

Nenhuma dessas opções deve ser ativada sem revisar os redirects do Supabase Auth e os links canônicos. Este trabalho não autoriza alterações no projeto Supabase.

## 4. Requisitos de publicação vigentes

- Para novos apps e atualizações móveis enviados ao Google Play a partir de **31/08/2026**, o target deve ser **Android 16 / API 36 ou superior**.
- Para contas pessoais criadas depois de **13/11/2023**, o Google Play exige um teste fechado com no mínimo **12 participantes inscritos continuamente por 14 dias** antes da solicitação de acesso à produção. Essa regra depende do tipo e da data de criação da conta.
- O pacote para envio à Play Store deve ser preparado como Android App Bundle (`.aab`).
- A chave de assinatura e os fingerprints SHA-256 devem ser tratados com segurança e não podem ser versionados no repositório.

## 5. Próximos passos na branch

1. Corrigir a base de ícones do manifesto com imagens raster de 192×192 e 512×512, preservando a marca PedeJá e verificando o recorte maskable.
2. Acrescentar testes automatizados para manifesto, ícones, escopo, start URL e registro do Service Worker.
3. Escolher e validar a origem HTTPS final e seu caminho raiz `/.well-known/assetlinks.json`.
4. Definir identificador Android permanente, nome de exibição, versão e estratégia de assinatura.
5. Gerar o projeto Bubblewrap com target API 36+ e compilar AAB.
6. Executar testes Android de login, recuperação de senha, navegação, carrinho, checkout, pedidos, permissões, links externos, câmera/localização quando aplicáveis e notificações.
7. Só então preparar a ficha da Play Store e o lançamento em teste interno/fechado.

## 6. Limites desta fase

- Não fazer commit em `main` nem mesclar a branch.
- Não executar migrations nem consultas de escrita no Supabase.
- Não ativar pagamentos ou notificações de produção.
- Não criar, armazenar ou publicar chaves de assinatura.
- Não afirmar que o app está pronto para a Play Store até compilar e validar o AAB e a associação Digital Asset Links.

## 7. Critério de conclusão

A fase estará concluída quando o manifesto cumprir os requisitos de instalação, os testes automatizados passarem, a origem TWA for confirmada publicamente, o projeto Android gerar um AAB para API 36+, e os fluxos críticos forem aprovados em dispositivo Android.
