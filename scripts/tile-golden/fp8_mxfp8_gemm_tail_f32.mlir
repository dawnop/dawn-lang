cuda_tile.module @m {
  entry @fp8_mxfp8_gemm_tail_f32(%arg0: tile<ptr<f8E4M3FN>>, %arg1: tile<ptr<f8E4M3FN>>, %arg2: tile<ptr<f8E8M0FNU>>, %arg3: tile<ptr<f8E8M0FNU>>, %arg4: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <f32: 0.0> : tile<128x128xf32>
    %2 = constant <i32: 0> : tile<i32>
    %3 = constant <i32: 3> : tile<i32>
    %4 = constant <i32: 1> : tile<i32>
    %5 = for %6 in (%2 to %3, step %4) : tile<i32> iter_values(%7 = %1) -> (tile<128x128xf32>) {
      %8 = assume div_by<16>, %arg0 : tile<ptr<f8E4M3FN>>
      %9 = make_tensor_view %8, shape = [131, 259], strides = [259, 1] : tensor_view<131x259xf8E4M3FN, strides=[259, 1]>
      %10 = make_partition_view %9 : partition_view<tile=(128x128), padding_value = zero, tensor_view<131x259xf8E4M3FN, strides=[259, 1]>, dim_map=[0, 1]>
      %11, %12, %13 = get_tile_block_id : tile<i32>
      %14, %15 = load_view_tko weak %10[%11, %6] token=%0 : partition_view<tile=(128x128), padding_value = zero, tensor_view<131x259xf8E4M3FN, strides=[259, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<128x128xf8E4M3FN>, token
      %16 = assume div_by<16>, %arg1 : tile<ptr<f8E4M3FN>>
      %17 = make_tensor_view %16, shape = [259, 195], strides = [195, 1] : tensor_view<259x195xf8E4M3FN, strides=[195, 1]>
      %18 = make_partition_view %17 : partition_view<tile=(128x128), padding_value = zero, tensor_view<259x195xf8E4M3FN, strides=[195, 1]>, dim_map=[0, 1]>
      %19, %20, %21 = get_tile_block_id : tile<i32>
      %22, %23 = load_view_tko weak %18[%6, %20] token=%0 : partition_view<tile=(128x128), padding_value = zero, tensor_view<259x195xf8E4M3FN, strides=[195, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<128x128xf8E4M3FN>, token
      %24 = assume div_by<16>, %arg2 : tile<ptr<f8E8M0FNU>>
      %25 = make_tensor_view %24, shape = [131, 9], strides = [9, 1] : tensor_view<131x9xf8E8M0FNU, strides=[9, 1]>
      %26 = make_partition_view %25 : partition_view<tile=(128x4), padding_value = zero, tensor_view<131x9xf8E8M0FNU, strides=[9, 1]>, dim_map=[0, 1]>
      %27, %28 = load_view_tko weak %26[%11, %6] token=%0 : partition_view<tile=(128x4), padding_value = zero, tensor_view<131x9xf8E8M0FNU, strides=[9, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<128x4xf8E8M0FNU>, token
      %29 = assume div_by<16>, %arg3 : tile<ptr<f8E8M0FNU>>
      %30 = make_tensor_view %29, shape = [9, 195], strides = [195, 1] : tensor_view<9x195xf8E8M0FNU, strides=[195, 1]>
      %31 = make_partition_view %30 : partition_view<tile=(4x128), padding_value = zero, tensor_view<9x195xf8E8M0FNU, strides=[195, 1]>, dim_map=[0, 1]>
      %32, %33 = load_view_tko weak %31[%6, %20] token=%0 : partition_view<tile=(4x128), padding_value = zero, tensor_view<9x195xf8E8M0FNU, strides=[195, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<4x128xf8E8M0FNU>, token
      %34 = mmaf_scaled %14, %22, %7, %27, %32 : tile<128x128xf8E4M3FN>, tile<128x128xf8E4M3FN>, tile<128x128xf32>, tile<128x4xf8E8M0FNU>, tile<4x128xf8E8M0FNU>
      continue %34 : tile<128x128xf32>
    }
    %35 = assume div_by<16>, %arg4 : tile<ptr<f32>>
    %36 = make_tensor_view %35, shape = [131, 195], strides = [195, 1] : tensor_view<131x195xf32, strides=[195, 1]>
    %37 = make_partition_view %36 : partition_view<tile=(128x128), padding_value = zero, tensor_view<131x195xf32, strides=[195, 1]>, dim_map=[0, 1]>
    %38, %39, %40 = get_tile_block_id : tile<i32>
    %41, %42, %43 = get_tile_block_id : tile<i32>
    %44 = store_view_tko weak %5, %37[%38, %42] token=%0 : tile<128x128xf32>, partition_view<tile=(128x128), padding_value = zero, tensor_view<131x195xf32, strides=[195, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
