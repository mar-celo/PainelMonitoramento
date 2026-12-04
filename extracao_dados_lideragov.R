# ==============================================================================.
# SOBRE -------
# ==============================================================================.

## Script criado para calcular indicadores de equidade i) de ativos e ii) de ingressos

## Relatórios de referência:

# 1. https://painelmonitoramento-dev.dth.api.gov.br/relatorios/indicador_11_equidade_distribuicao.html
# 2. https://painelmonitoramento-dev.dth.api.gov.br/relatorios/indicador_17_equidade_ingressos.html

## Indicadores associados:

# equidade de estatutários ativos: 11, 92, 93
# equidade de estatutários ingressantes: 17, 94, 95


# ==============================================================================.
# A. CONFIGURAÇÕES INICIAIS E BIBLIOTECAS -------
# ==============================================================================.

rm(list = ls()); gc()
# abre pacotes-------------------------------------------------------------

library(dplyr)
library(data.table)
library(reticulate)
library(sparklyr)
library(stringr)
library(lubridate)
library(DBI)
library(sparklyr)
library(stringr)
library(reticulate)
library(janitor)
library(readxl)
library(geobr)
library(basedosdados)

# objetos e diretório  --------------------------------------------------------
output_pfgp <- file.path('data-raw','data_pfgp')
dir.create(output_pfgp,showWarnings = F)


# ==============================================================================.
# B. CONEXÃO as fontes de dados -------
# ==============================================================================.

use_virtualenv(Sys.getenv("venv_path"), required = TRUE)
sc <- spark_connect(
  master     = Sys.getenv("master"),
  method     = Sys.getenv("method"),
  cluster_id = Sys.getenv("cluster_id"),
  token      = Sys.getenv("token_databricks3"),
  envname    = Sys.getenv("venv_path")
)

#### > conexão com dados LideraGov -----

participantes <- spark_read_parquet(
  sc,
  name = "tmp_parquet_abfss",
  path = "abfss://ouro@stomgiprd.dfs.core.windows.net/BD_LIDERAGOV/infos_lidera_gov/")




# Removendo duplicatas e definindo datas do Lideragov
lideragov_nodup <-
  participantes %>%
  select(nu_cpf,
         no_servidor,
         edicao,
         mes) %>%
  mutate(dt_inicio = to_date(mes,'dd/MM/yyyy'),
         mes_inicio_lidera = as.integer(date_format(dt_inicio,'yyyyMM'))) %>%
  distinct()

## meses e anos do lideraGov (para extrair do Tabelão)
datas_lidera <- lideragov_nodup %>%
  select(mes,dt_inicio,mes_inicio_lidera) %>%
  distinct() %>%
  collect()  %>%
  mutate(mes_fim_lidera = format(dt_inicio + months(9),"%Y%m") %>% as.integer
         )


meses_lideragov_ini <- datas_lidera$mes_inicio_lidera %>% sort %>% as.character()
meses_lideragov_fim <- datas_lidera$mes_fim_lidera %>%  sort %>% as.character()
ano_lideragov_fim <- (meses_lideragov_fim %>% as.numeric) %/% 100 %>% unique()


#### > cruzamento dados LideraGov x fato_servidor -----

dim_cor_origem <-  spark_read_parquet(
  sc,
  name = "dim_cor",
  path = "abfss://ouro@stomgiprd.dfs.core.windows.net/BD_LIDERAGOV/dimCorOrigemEtnica/") %>%
  select(co_cor_origem_etnica,
         no_cor) %>%
  rename(no_cor_origem_etnica = no_cor)

dim_deficiencia_fisica <-  spark_read_parquet(
  sc,
  name = "dim_pcd",
  path = "abfss://ouro@stomgiprd.dfs.core.windows.net/BD_LIDERAGOV/dimDeficienciaFisica/")

fato_servidor <- spark_read_parquet(
  sc,
  name = "ft_servidor",
  path = "abfss://ouro@stomgiprd.dfs.core.windows.net/BD_LIDERAGOV/fato_servidor_lidera_gov/") %>%
  select(nu_cpf,
         co_sexo,
         co_cor_origem_etnica,
         co_grupo_deficiencia_fisica) %>%
  distinct() %>%
  mutate( pcd = ifelse(is.na(co_grupo_deficiencia_fisica),
                       "Pessoa SEM deficiência",
                       "Pessoa COM deficiência")) %>%
  left_join(dim_cor_origem,by = "co_cor_origem_etnica")


# lideragov_nodup <- full_join(fato_servidor,lideragov_nodup,by = c("nu_cpf"))

#### > dados para extração dos tabelões no SIAPE -----

## agregados mínimos para os indicadores
agreg_min <- c(# "CO_ORGAO",
  # "SG_ORGAO",
  # "NO_ORGAO",
  # "NO_NATUREZA_JURIDICA",
  'pcd',
  'NO_COR_ORIGEM_ETNICA',
  'CO_SEXO'
) %>%
  tolower()

## Conexão para tabelão do Denis
tabelao_denis <- sdf_sql(sc,"SELECT * FROM `mgi-prata`.cginf_prata.vw001_tabelao_serv") %>%
  # pegando colunas específicas do tabelão, incluindo o mês de competência
  select(nu_cpf,
         compet,
         co_orgao,
         mat_serv,
         co_crh_matricula,
         var_0001_situacao,
         var_0048_qtd_serv_p,
         co_grupo_deficiencia_fisica,
         no_cor_origem_etnica,
         co_sexo,
         sg_funcao,
         sg_niv_fun
         ) %>%
  distinct() %>%
  mutate(pcd = ifelse(co_grupo_deficiencia_fisica %in% 0,
                      "Pessoa SEM deficiência",
                      "Pessoa COM deficiência"))

## meses disponíveis no tabelão
meses_tabelao <- tabelao_denis %>%
  mutate(ano = as.numeric(substr(compet,1,4)),
         mes = as.numeric(substr(compet,5,6))) %>%
  select(ano,mes) %>%
  distinct() %>%
  collect() %>%
  setDT() %>%
  setorder(ano,mes) %>%
  .[,`:=`(compet = as.character(100*ano + mes),
          compet.i = 100*ano + mes)]

# ano corrente
ano_cor <- year(Sys.Date())

## meses de filtro do tabelão para indicadores de representatividade
meses_represent <- meses_tabelao[ano %in% ano_lideragov_fim,
                                 .(compet = tail(compet,1),
                                   compet.i = tail(compet.i,1)),
                                 .(ano)]

## colunas em comum com o lideragov

## tabelão cruzado com lideragov
tabelao_lidera <-
  left_join(
    lideragov_nodup,
    tabelao_denis,
    by = c('nu_cpf')
  ) %>%
  mutate(nu_matricula_ficha_fina_hist =
           paste0(compet,
                  co_orgao,
                  ifelse(nchar(mat_serv) == 6 ,"0",""),
                  mat_serv))


#### > conexão com dados da ficha financeira (só rendimentos, sem descontos) -----

## ficha financeira
ficha_financeira <- sdf_sql(sc,"SELECT * FROM `mgi-ouro`.`bd_siape_financeiro`.`ficha-fina`") %>%
  select(nu_matricula_ficha_fina_hist,
         in_rendimento_desconto,
         co_rubrica,
         va_rubrica
         )


## descrições das rubricas
dim_rubrica <- sdf_sql(sc,"SELECT * FROM `mgi-ouro`.`bd_siape_financeiro`.`rubrica`") %>%
  select(co_rubrica,
         no_rubrica,
  ) %>%
  distinct() %>%
  collect() %>%
  setDT()


# cruzando ficha financeira com tabelão do lideragov
tabelao_lidera_ficha <-
  left_join(tabelao_lidera,
            ficha_financeira,
            by = 'nu_matricula_ficha_fina_hist')

## trazendo para a memória RAM
tabelao_lidera_ficha.dt <- collect(tabelao_lidera_ficha) %>% setDT()


## exemplo de caso com 'buraco'
tabelao_lidera_ficha.dt[nu_cpf == '8551111',] %>% View



## apenas a última competência disponível antes do início do Lidera, e todas as posteriores
tabelao_lidera_ficha.dt[,compet.i := as.integer(compet)]
tabelao_lidera_ficha.dt[,antes_lidera := compet.i <= mes_inicio_lidera]
tabelao_lidera_ficha.dt[,maior_mes_antes := max(compet.i),
                        .(nu_cpf,antes_lidera)]


## filtrando nas competências de interesse
tabelao_lidera_ficha.dt <- filter(tabelao_lidera_ficha.dt,!(antes_lidera & compet.i != maior_mes_antes))



tabelao_lidera_ficha.dt[,
                        .(na_tabelao = any(is.na(mat_serv)),
                          na_ficha = any(is.na(co_rubrica)) & !any(in_rendimento_desconto %in% 1)),
                        .(nu_cpf,var_0001_situacao,var_0048_qtd_serv_p,antes_lidera)] %>%
  .[,.(.N,
       n_cpf = n_distinct(nu_cpf),
       n_na_tabelao = sum(na_tabelao),
       n_na_ficha = sum(na_ficha),
       p_na_tabelao = mean(na_tabelao),
       p_na_ficha = mean(na_ficha)),
    .(antes_lidera,var_0001_situacao,var_0048_qtd_serv_p)] %>%
  setorder(antes_lidera,var_0001_situacao,var_0048_qtd_serv_p) %>%
  print()



#### > Download base de gratificações --------

## preparando links
link_dadosgov_grat <- "https://repositorio.dados.gov.br/segrt/gratificacoes/"
datas_disponiveis <- seq(as.Date('20210801',"%Y%m%d"),Sys.Date() - months(1)) %>%
  format("%Y%m") %>%
  unique()
subpasta <- ifelse(substr(datas_disponiveis,1,4) == '2026','2026/',"")

## lista de todos os links
links_disponiveis <-
  paste0(link_dadosgov_grat,
         subpasta,
         'Gratificacoes_',
         datas_disponiveis,
         ".csv")

## baixando tudo e pegando relação única de gratificações
sapply(links_disponiveis,
       function(lnk){
         tf <- tempfile()
         teste_dw <- try(download.file(url = lnk,destfile = tf),silent = T)
         if(inherits(teste_dw,"try-error")) return(NULL)

         Sys.sleep(0.5)

         dadosvov_grat.dt <- fread(tf,encoding = 'Latin-1')
         dadosvov_grat.dt[,.(compet  = gsub("(.*Gratificacoes_)|(\\.csv)","",lnk),
                             NOME_RUBRICA)] %>%
           unique %>%
           return()
         },
       simplify = F) %>%
  rbindlist(fill = T) -> lista_rubricas

## breve checagem de descrições que não estão na base de rubricas
lista_rubricas[,setdiff(NOME_RUBRICA , dim_rubrica$no_rubrica) %>% unique] -> lista_fora
if(length(lista_fora) > 0) warning("Há descrições de gratificações que não constam na base de rubricas")

## definindo na dim_rubrica quem está na lista de gratificações e cruzando base
dim_rubrica[,gratificacao := no_rubrica %in% unique(lista_rubricas$NOME_RUBRICA)]

tabelao_lidera_ficha.dt <- left_join(tabelao_lidera_ficha.dt,dim_rubrica)

# salvando previamente (NÃO COMITAR)
save(tabelao_lidera_ficha.dt,file = '~/tabelao_lidera_ficha.rda')

# ==============================================================================.
# C. Ajustes e agregações ----
# ==============================================================================.


#### > LideraGov: agregados por variáveis e edição -----
so_lidera_equidade_tab <- lideragov_nodup %>%
  group_by(dt_inicio,
           edicao,
           co_sexo,
           no_cor_origem_etnica,
           pcd) %>%
  summarise(n_edicao = n(),
            n_cpf = n_distinct(nu_cpf))  %>%
  collect() %>%
  left_join(datas_lidera, by = "dt_inicio") %>%
  setorder(dt_inicio,
           co_sexo,
           no_cor_origem_etnica,
           pcd) %>%
  setDT

# agregados acumulados
so_lidera_equidade_tab <-
  sapply(unique(so_lidera_equidade_tab$compet),
         function(ml){
           so_lidera_equidade_tab[compet <= ml,
                                  .(compet = ml,
                                    n = sum(n_cpf)),
                                  .(co_sexo,no_cor_origem_etnica,pcd)
           ]
         },
         simplify  = F) %>% rbindlist(fill = T) %>%
  left_join(so_lidera_equidade_tab) %>%
  # compatibilizações de colunas
  .[,`:=`(
    # sexo como 'Homens' ou 'Mulheres
    sexo = ifelse(co_sexo == "F","Mulheres","Homens"),

    ## cor/origem étnica agregando pretos e pardos em negros
    no_cor_origem_etnica_ag = ifelse(no_cor_origem_etnica %in% c("PRETA","PARDA"),
                                     "NEGRA",
                                     no_cor_origem_etnica)
  )]


#### > SIAPE: Rodando consulta para cada mês ----





lista_orgaos <- list()

ti <- Sys.time()
ativos_equidade_list <-
  sapply(meses_analise,
         function(m){
           cat("Conectando tabelão de ",m,"\n")
           df_tabelao <- spark_read_csv(
             sc,
             name = "tabelao2",
             path = paste0(path_tabeloes,"VW001_TABELAO_SERV_",m,".csv")) %>%
             janitor::clean_names()

           colunas_dispoiniveis <- colnames(df_tabelao)

           # se lista é uma string só, separador tá errado, tentando outro
           if(length(colunas_dispoiniveis) == 1){
             cat("Conectando tabelão de ",m,"\n")
             df_tabelao <- spark_read_csv(
               sc,
               name = "tabelao2",
               delimiter = ";", # mudando separador aqui
               path = paste0(path_tabeloes,"VW001_TABELAO_SERV_",m,".csv")) %>%
               janitor::clean_names()

             colunas_dispoiniveis <- colnames(df_tabelao)

           }

           # return(colunas_dispoiniveis)})

           lista_orgaos[[m]] <<- df_tabelao %>%
             select(compet,co_orgao,no_orgao,sg_orgao) %>%
             collect %>%
             unique()

           cat("Filtro PEP e removendo duplicatas\n\n")
           ativos_lidera <-
             df_tabelao %>%
             filter(var_0001_situacao %in% 'ATIVO' & var_0048_qtd_serv_p %in% c('1',1)) %>%
             mutate(pcd = ifelse(co_grupo_deficiencia_fisica %in% 0,
                                 "Pessoa SEM deficiência",
                                 "Pessoa COM deficiência")) %>%
             select(
               compet,
               nu_cpf,
               no_servidor,
               one_of(c(agreg_min))
             ) %>%
             distinct()

           cat("Agregando\n\n")
           ativos_lidera  %>%
             group_by(
               across(
                 all_of(
                   c('compet',
                     agreg_min)
                   )
                 )
               ) %>%
             summarise(n = n_distinct(nu_cpf)) %>%
             collect() %>%
             setDT() -> tb_lidera
           Sys.sleep(10)
           return(tb_lidera)
           },
         simplify = F)
(tf <- difftime(Sys.time(),ti,units = "secs"))

# juntando todas as competências
lidera_equidade_tab <- rbindlist(ativos_equidade_list,fill = T)
lista_orgaos_tab <- rbindlist(lista_orgaos,fill = T)



#### > ajustes nas variáveis ----

# compatibilizações de colunas
lidera_equidade_tab[,`:=`(

  # sexo como 'Homens' ou 'Mulheres
  sexo = ifelse(co_sexo == "F","Mulheres","Homens"),


  ## cor/origem étnica agregando pretos e pardos em negros
  no_cor_origem_etnica_ag = ifelse(no_cor_origem_etnica %in% c("PRETA","PARDA"),
                                   "NEGRA",
                                   no_cor_origem_etnica)
)]


# renomeando competencia
# setnames(lidera_equidade_tab,"compet_x","compet")


# termos que significam NA como NA
categorias_interesse <- setdiff(names(lidera_equidade_tab),c('compet','lidera','n'))

lidera_equidade_tab[,c(categorias_interesse) :=
                      lapply(.SD,function(x){
                        ifelse(x %in% c(NA,'NAO_SE_APLICA','N�O INFORMADO'),
                               NA,
                               x)
                      }),
                    .SDcols = categorias_interesse
                    ]



categorias_interesse2 <- c('pcd','no_cor_origem_etnica','no_cor_origem_etnica_ag','co_sexo','sexo')
so_lidera_equidade_tab[,c(categorias_interesse2) :=
                         lapply(.SD,function(x){
                           ifelse(x %in% c(NA,'NAO_SE_APLICA','N�O INFORMADO'),
                                  NA,
                                  x)
                           }),
                       .SDcols = categorias_interesse2]



#### >  equidades, proporções e chi-quadrados cruzados -----

## função para agregar nas variáveis de interesse e juntar com lidera
agrega_junta_lidera <- function(dt_siape,dt_lidera,vars.v,cruzados = T){
  if(cruzados){
    # agregando siape
    dt_siape_ag <- dt_siape[,.(n_siape = sum(n,na.rm = T)),
                            by = c('compet',vars.v)] %>%
      # percentuais no SIAPE
      .[,`:=`(p_siape = n_siape/sum(n_siape)),.(compet)]

    # agregando lidera
    dt_lidera_ag <- dt_lidera[,.(n_lidera = sum(n,na.rm = T)),
                              by = c(compet,vars.v)] %>%
      # percentuais no lidera
      .[,`:=`(p_lidera = n_lidera/sum(n_lidera,na.rm = T))]

    # juntando
    dt_ag <- left_join(dt_siape_ag,dt_lidera_ag,by = c('compet',vars.v))


    # identificando onde tem vazios
    dt_ag[,any_vazio :=
            eval(
              parse(
                text =
                  paste0(
                    # "grepl(",
                    "(",
                    vars.v,
                    " %in% c(NA,'NAO_SE_APLICA','N�O INFORMADO'))",
                    collapse = "|"
                  )
              )
            )
    ]

  }else{

    # agregando siape
    dt_siape_ag <-
      melt(dt_siape,
           id.vars = c('compet','n'),
           measure.vars = vars.v,
           variable.name = 'variavel',
           value.name = 'categoria') %>%
      .[,.(n_siape = sum(n,na.rm = T)),
        by = c('compet','variavel','categoria')] %>%
      # percentuais no SIAPE
      .[,`:=`(p_siape = n_siape/sum(n_siape)),
        .(compet,variavel)]

    # agregando lidera
    dt_lidera_ag <-
      dt_lidera %>%
      copy %>%
      melt(id.vars = c('compet','n'),
           measure.vars = vars.v,
           variable.name = 'variavel',
           value.name = 'categoria') %>%
      .[,.(n_lidera = sum(n,na.rm = T)),
        by = c('compet', 'variavel','categoria')] %>%
      # percentuais no lidera
      .[,`:=`(p_lidera = n_lidera/sum(n_lidera,na.rm = T)),
        .(compet,variavel)]


    # juntando
    dt_ag <- left_join(dt_siape_ag,dt_lidera_ag,by = c('compet',"variavel","categoria"))


    # identificando onde tem vazios
    dt_ag[,any_vazio := is.na(categoria) | grepl("(^| )((NA)|(NAO_SE_APLICA)|(N.*O INFORMADO))($|\\,| )",
                                                 categoria,
                                                 ignore.case = T)]

  }
  return(dt_ag)
}


# ==============================================================================.
# D. Representatividade no LideraGov ----
# ==============================================================================.



## função chi-quadrado para aderencia
calcula_chisq_aderencia <- function(p.v,pi.v){
  # stopifnot(sum(p.v) %in% c(1,100) & sum(pi.v)  %in% c(1,100))

  #retirando vazios e zeros
  p_vazios_n0  <- is.finite(p.v)
  pi_vazios_n0 <- is.finite(pi.v) & pi.v > 0

  p.v_n <- p.v[p_vazios_n0 & pi_vazios_n0]
  pi.v_n <- pi.v[p_vazios_n0 & pi_vazios_n0]

  if(length(p.v_n) >= 2 & length(pi.v_n) >= 2){
    if(sum(p.v_n) > 1) p.v_n <- p.v_n/100
    if(sum(pi.v_n) > 1) pi.v_n <- pi.v_n/100
    chisq.n <- sum(((p.v_n - pi.v_n)^2)/pi.v_n)
    return(chisq.n)
  }else{
    return(numeric(0))
  }
}

## totais apenas do lidera

#### >  equidades, proporções e chi-quadrados marginais -----

## percentuais marginais nas variáveis de interesse e outras
ativos_equidade_marginais <- agrega_junta_lidera(lidera_equidade_tab,
                                                 so_lidera_equidade_tab,
                                                 vars.v = c("no_cor_origem_etnica_ag",
                                                            "sexo",
                                                            "pcd"),
                                                cruzados = F)

## se não é vazio e é NA em n_lidera, revisar
ativos_equidade_marginais[!(any_vazio),
                          `:=`(n_lidera = ifelse(is.na(n_lidera),0,n_lidera),
                               p_lidera = ifelse(is.na(p_lidera),0,p_lidera)
                               )]

## razões de equidade cruzadas
ativos_equidade_marginais[,`:=`(equidade_marginais = p_lidera/p_siape)]

## total observado no SIAPE no mês
ativos_equidade_marginais[,`:=`(geral_lidera = sum(n_lidera,na.rm = T)),
                          .(compet,variavel)]

## maior razão de probabilidade possível
ativos_equidade_marginais[,`:=`(razao_prop     = ifelse(n_siape > geral_lidera,
                                                        (1-p_siape)/p_siape,
                                                        NA)
                                )]



## medidas qui-quadrado cruzadas, mês a mês
ativos_equidade_marginais[!(any_vazio),# & compet > 201912,
                          .(n_categ = .N,
                            qui_quadrado = calcula_chisq_aderencia(p_lidera,p_siape)
                            ),
                            .(variavel,compet)] -> equidade_chisq_marginais


## contingência
equidade_chisq_marginais[,`:=`(coef_contin = sqrt(qui_quadrado/n_categ))]




### > salvando bases -------
saveRDS(lidera_equidade_tab,'data-raw/data_pfgp/lidera_equidade_tab.rds')
saveRDS(lista_orgaos_tab,'data-raw/data_pfgp/lista_orgaos_tab.rds')

# salvando coeficientes
save(ativos_equidade_marginais,
     equidade_chisq_marginais,
     file = 'data-raw/data_pfgp/lidera_equidade_marginais.rda')

