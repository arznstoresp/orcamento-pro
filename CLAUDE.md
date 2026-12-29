# Orçamento Pro — CLAUDE.md

Sistema de orçamentos, vendas, estoque e financeiro para pequenos negócios (MEI).
PWA instalável, **100% client-side**, sem backend próprio.

## Arquitetura: single-file, vanilla, sem build

Todo o app vive em **`index.html`** (um único arquivo, ~9.400 linhas): um bloco
`<style>`, todo o HTML das telas, e um único bloco `<script>` com ~450 funções
globais. Não há framework (React/Vue/etc.), não há bundler, não há módulos ES
(`import`/`export`), não há passo de build — o arquivo é servido como está.

**Antes de propor dividir isso em módulos/framework**: é uma decisão deliberada
do projeto (facilita deploy — copiar um arquivo — e instalação como PWA offline).
Não sugerir migração de stack sem o usuário pedir.

Arquivos de apoio:
- `manifest.json` — metadados do PWA (ícones, cores, start_url).
- `service-worker.js` — cache network-first com fallback offline.
- `icon-*.png` — ícones em vários tamanhos.

## Persistência: `localStorage`, sem servidor

Não há banco de dados nem API própria. Todo o estado do negócio (orçamentos,
produtos, clientes, OS, funcionários, templates, config da empresa) é
JSON serializado em `localStorage`, sob chaves prefixadas **`orcpro_*`**
(ex.: `orcpro_hist`, `orcpro_produtos`, `orcpro_clientes`, `orcpro_os`,
`orcpro_funcs`, `orcpro_templates`, `orcpro_emp`, `orcpro_cnt`).

Padrão consistente por entidade — **seguir esse padrão ao adicionar uma nova**:
```js
function getX(){ try{ return JSON.parse(localStorage.getItem('orcpro_x')||'[]'); }catch(e){ return []; } }
function saveX(arr){ return gravarSeguro('orcpro_x', JSON.stringify(arr), 'rótulo legível'); }
```
`gravarSeguro(chave, valor, rotulo)` centraliza a gravação seguramente
(trata `QuotaExceededError` de estouro de cota do `localStorage` e avisa o
usuário). **Nunca chamar `localStorage.setItem` diretamente** para dados de
entidade — sempre passar por `gravarSeguro`.

Integrações externas são opcionais e não substituem o `localStorage`:
- **ViaCEP** — autocompletar endereço a partir do CEP.
- O app deve continuar funcionando 100% offline sem essas integrações.

## Sincronização em nuvem (Supabase) — regras

- Login por e-mail/senha (Supabase Auth). A chave da nuvem é o id do DONO dos dados; a equipe
  (mãe, vendedor) entra com o próprio login e é liberada na tabela `orcpro_acessos` (papel `admin`/`vendedor`).
- O sync (`ciclo()`) SEMPRE baixa/mescla antes de enviar. Navegador vazio adota a nuvem inteira;
  com dados, faz união por `id` (`fundirRegistros`). Nunca enviar lista/objeto vazio por cima de dado existente.
- O sync inicial roda em `fecharLoginEIniciar` ANTES das rotinas que gravam dados. Não inverter essa ordem.
- Novos tipos de dado precisam entrar em `TIPOS` (e gravar via `gravarSeguro`) para sincronizar.
- Cópias datadas ficam em `orcpro_dados_versoes` (botão "Versões"); backup em arquivo `.json` a cada 30 dias.
- Papel `vendedor` esconde custos/margens só visualmente (CSS `body.papel-vendedor`); não é barreira de segurança.
- Fluxo de trabalho: commit direto no `main`, mostrar o diff antes, nunca sobrescrever dados sem comparar.

## Produtos: lista própria e base da XBZ

- `orcpro_produtos` guarda só os produtos da pessoa. A base da XBZ fica no Supabase e é lida pelo Gerador
  (`catalogo.html`, com cópia de 12 h em IndexedDB). As outras telas a consultam por `motorXbz()`; não importar a base para o `localStorage`.
- A base tem o preço de custo: só é lida com o token do login (`_tokenSupa`), nunca com a chave pública. O link do cliente não a consulta.
- A margem do app é uma só (`getMargem()`/`setMargem()`, tela Precificação). O Gerador começa com ela e pode usar outra só no pedido.
- O que a pessoa paga em cada personalização (DTF Têxtil, DTF UV, Coconut Ice) fica em `orcpro_pers_valores`, aba Meus valores da Precificação.
  Só ela preenche: não colocar valores de fornecedor no código (o repo é público).
- `ehCopiaXbz(p)` reconhece as cópias antigas nunca editadas: somem das buscas e só são apagadas pela pessoa, em Produtos.
- Ao apagar vários registros de uma vez, gravar os ids em `orcpro_excluidos`: o sync ignora quedas grandes na lista e os traria de volta.

## Avisos: retorno e estoque

- Data de retorno do cliente (`followup`) só conta se `retornoValido(c, abertos)`: marcada pela pessoa (`retornoManual`) ou com orçamento em aberto.
  Contadores, filtro e Dashboard usam essa função; não comparar `followup` com a data direto.
- Aviso de estoque tem um critério só, `estoqueAbaixo(qtd,min)`: abaixo do mínimo, e mínimo 0 = sem aviso. Contar por produto (`produtoAbaixoDoMinimo`).
- Pode haver mais de um produto com o mesmo nome (um por cor): procurar a variação em todos.

## Roupas: um cadastro por modelo, grade de cor por tamanho

- Cada variação é uma cor num tamanho, com `estoqueQtd`, `custo`, `varejo` e `atacado` próprios (vazio = valor do produto). Não criar um produto por cor.
- `temGrade(p)` decide a tela em grade (`gradeHTML`/`lerGrade`), a mesma no cadastro, na compra, na venda e na contagem.
- Achar variação sempre por `acharVariacao`/`obterVariacao` (ignoram acento, maiúscula e modelo Adulto/Plus Size); custo por `custoVariacao`.
- Preço por quantidade em reais: `faixasPreco` ([{de,preco,tams}]), só em produto com grade. `precoPorQuantidade(destino)` soma todas as cores e tamanhos
  do produto no pedido e acerta as linhas com `data-price-auto="1"`; preço digitado ou já salvo não muda. Faixa vazia usa o preço do cadastro e avisa.
  Canecas e demais produtos seguem por linha com `precoSemVariacao`: `atacadoNiveis` (%) e, sem ele, `atacado` a partir de `minAtacado`.
  A regra é a mesma no orçamento e na Venda Rápida.
- `nomesAntigos` no produto liga ao cadastro único as vendas e notas feitas com o nome antigo.
- A nota de compra atualiza o custo daquele tamanho; venda já salva mantém o custo dela.
- Venda de roupa sem tamanho escrito não baixa estoque: fica `_tamanhosPendentes` até a pessoa informar.

## Navegação: SPA de view única, tudo no DOM

Não há roteador nem re-render por template. Todas as "telas" (`view-dash`,
`view-form`, `view-hist`, `view-cat`, etc.) já existem no DOM, ocultas por
`display:none`. Trocar de tela é `showView(nome)`, que:
1. Alterna `display` das `#view-<nome>`;
2. Marca o botão ativo na sidebar (`.nb.active`);
3. Atualiza título/subtítulo da topbar e os botões de ação (`acts[nome]`);
4. Persiste a última tela em `localStorage.orcpro_last_view` (exceto `preview`).

Ao adicionar uma tela nova: registrar o nome no array `views` de `showView()`,
criar `<div id="view-nomedatela">`, botão `<button class="nb" id="nb-nomedatela" onclick="showView('nomedatela')">` na sidebar, e entrada em `acts{}`/`titles{}`.

O menu tem 12 itens. Tela de uso menos frequente não ganha botão no menu: entra em `TELA_PAI` (qual item acende)
e `ABAS_TELA` (abas no topo da tela). Máquinas é uma aba da Precificação e a DRE fica dentro de Resultado (`view-mei`).

Prazo por categoria (`cfg.prazoCats`, "Categoria: 7" ou "Categoria: 7 a 15", dias úteis): só entra ao salvar com o prazo vazio, e vale o que termina
mais tarde entre os itens (`calcularPrazoAutomatico`). A categoria do produto precisa estar na lista de Minha Empresa. `'Canecas'` é usada no código
(custo da sublimação): não renomear nem dar essa categoria a insumo.

Minha Empresa é dividida em seções `<details class="emp-sec">` fechadas, cada uma com uma linha de resumo (`resumosEmpresa()`). Campo novo entra numa
seção existente. Cópia e sincronização são só pela nuvem (Supabase) e por arquivo; o Google Drive foi retirado.

Catálogos salvos no Gerador guardam a foto reduzida (`aliviarCatalogo`, até 1400 px, marca `base.leve`) e sem miniatura, refeita ao abrir.
Os salvos antes disso ficam com a foto original (`base.inteira`), a pedido da pessoa: não reduzir.

## Modais: convenção de classe, não display

Modais usam `className` em vez de `style.display`:
```js
ge('modal-x').className='modal-overlay open';   // abrir
ge('modal-x').className='modal-overlay';        // fechar
```
Cada modal tem `open<Entidade>Modal(id)` (id opcional = editar; sem id = criar)
e `close<Entidade>Modal()`.

## Convenções de nomenclatura

- **Funções e comentários em português** (`getClientes`, `salvarOrcamento`,
  `renderHist`, `deletarOS`) — manter o idioma ao adicionar código novo.
- Helpers curtos e globais usados em todo o arquivo: `ge(id)` (`getElementById`),
  `val(id)`/`setVal(id,v)` (ler/escrever `.value`), `fmt(n)` (formata reais),
  `fmtPct`, `fmtDt`, `hoje()`.
- Padrão por entidade: `getX()` / `saveX()` / `renderX()` / `openXModal()` /
  `closeXModal()` / `deleteX(id)` / `editX(id)`.
- IDs de elementos seguem o padrão `view-<tela>`, `nb-<tela>` (nav button),
  `modal-<nome>`.

## Tema

Dark é o padrão em todas as telas (variáveis CSS em `:root`, prefixo `--dark-*`).
Cores semânticas fixas: verde=sucesso/positivo, vermelho=erro/negativo,
azul=informativo, amarelo=alerta. Reaproveitar as classes existentes
(`.badge`/`.bp`/`.bo`/`.br`/`.bbl`/`.by`, `.info-box`/`.warn-box`/
`.success-box`/`.alert-box`) em vez de criar novas cores.

## Autenticação / permissões

Não há servidor de autenticação. Há uma tela de PIN local (`initPIN`) e uma
lista `TELAS_RESTRITAS` (junto de `showView`) que esconde itens de menu por
papel de usuário — é controle de acesso **apenas client-side** (não é uma
barreira de segurança real, é UX para não confundir usuários com menos permissão).

## Ao editar

- Este é um arquivo de **quase 600 KB**: ler/editar em trechos localizados
  (por função ou por seção `<!-- COMENTÁRIO -->`) em vez do arquivo inteiro.
- Não há testes automatizados nem linter configurado neste repo — validar
  manualmente abrindo o `index.html` no navegador.
- Não introduzir dependências novas sem necessidade clara; o app hoje só
  carrega uma lib externa via CDN (`xlsx.js`).
